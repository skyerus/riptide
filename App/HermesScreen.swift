import RiptideCore
import SwiftUI
import UIKit
@preconcurrency import WebRTC

enum BrowserEngineMode: Equatable {
    case nativeWebKit
    case sharedChrome
}

struct HermesScreen: View {
    let remote: RemoteProfile?
    let credential: String
    let customTransport: (any JSONMessageTransport)?
    let customNativeTunnel: VPSBrowserTunnel?
    let nativeWorkspaceID: UUID
    let initialURL: URL?
    let onDismissToChat: () -> Void
    let onDoneNotifyAgent: () -> Void

    @State private var engineMode: BrowserEngineMode
    @State private var nativeBrowser: NativeVPSBrowserSession
    @State private var nativeGeneration = UUID()
    @State private var pendingNativeURL: URL?
    @State private var pendingNativeCookies: [RemoteBrowserCookie] = []
    @State private var pendingChromeURL: String?
    @State private var pendingChromeCookies: [RemoteBrowserCookie] = []
    @State private var browser = RemoteBrowserConnection()
    @State private var isEditingAddress = false
    @State private var addressDraft = ""
    @State private var showKeyboardBar = false
    @State private var keyboardText = ""
    @State private var isPasswordEntry = false
    @State private var showTabSwitcher = false
    @State private var shareURL: IdentifiableBrowserURL?
    @State private var tapIndicator: CGPoint?
    @State private var viewportSize: CGSize = .zero
    @State private var isClosing = false
    @State private var desktopRequested = false
    @State private var promptAnswer = ""
    @FocusState private var addressFocused: Bool
    @FocusState private var textInputFocused: Bool
    @FocusState private var passwordInputFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale

    init(
        remote: RemoteProfile,
        credential: String,
        initialMode: BrowserEngineMode = .nativeWebKit,
        initialURL: URL? = nil,
        onDismissToChat: @escaping () -> Void = {},
        onDoneNotifyAgent: @escaping () -> Void = {}
    ) {
        self.remote = remote
        self.credential = credential
        self.customTransport = nil
        self.customNativeTunnel = nil
        self.nativeWorkspaceID = remote.id
        self.initialURL = initialURL
        self.onDismissToChat = onDismissToChat
        self.onDoneNotifyAgent = onDoneNotifyAgent
        _engineMode = State(initialValue: initialMode)
        _nativeBrowser = State(initialValue: NativeVPSBrowserSession(workspaceID: remote.id))
        _pendingNativeURL = State(initialValue: initialURL)
    }

    init(
        transport: any JSONMessageTransport,
        onDismissToChat: @escaping () -> Void = {},
        onDoneNotifyAgent: @escaping () -> Void = {}
    ) {
        let fixtureID = UUID(uuidString: "00000000-0000-4000-8000-00000000B001")!
        self.remote = nil
        self.credential = ""
        self.customTransport = transport
        self.customNativeTunnel = nil
        self.nativeWorkspaceID = fixtureID
        self.initialURL = nil
        self.onDismissToChat = onDismissToChat
        self.onDoneNotifyAgent = onDoneNotifyAgent
        _engineMode = State(initialValue: .sharedChrome)
        _nativeBrowser = State(initialValue: NativeVPSBrowserSession(workspaceID: fixtureID))
    }

    init(
        nativeTunnel: VPSBrowserTunnel,
        workspaceID: UUID = UUID(uuidString: "00000000-0000-4000-8000-00000000B002")!,
        initialURL: URL? = nil,
        onDismissToChat: @escaping () -> Void = {},
        onDoneNotifyAgent: @escaping () -> Void = {}
    ) {
        self.remote = nil
        self.credential = ""
        self.customTransport = nil
        self.customNativeTunnel = nativeTunnel
        self.nativeWorkspaceID = workspaceID
        self.initialURL = initialURL
        self.onDismissToChat = onDismissToChat
        self.onDoneNotifyAgent = onDoneNotifyAgent
        _engineMode = State(initialValue: .nativeWebKit)
        _nativeBrowser = State(initialValue: NativeVPSBrowserSession(workspaceID: workspaceID))
        _pendingNativeURL = State(initialValue: initialURL)
    }

    private var activePageState: RemoteBrowserPageState {
        engineMode == .nativeWebKit ? nativeBrowser.pageState : browser.page
    }

    private var canSwitchToSharedChrome: Bool {
        remote != nil || customTransport != nil
    }

    private var canSwitchToNative: Bool {
        remote != nil || customNativeTunnel != nil
    }

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground)
                .ignoresSafeArea()

            if engineMode == .nativeWebKit, let error = nativeBrowser.error {
                errorState(error)
            } else if engineMode == .sharedChrome, let error = browser.error {
                errorState(error)
            } else {
                VStack(spacing: 0) {
                    topProgressStrip

                    if engineMode == .nativeWebKit {
                        nativeViewportArea
                    } else {
                        sharedChromeViewportArea
                    }

                    if engineMode == .sharedChrome, browser.usesTouch, showKeyboardBar, let input = browser.page.focusedInput {
                        touchKeyboardBar(input)
                    } else if engineMode == .sharedChrome, showKeyboardBar && !browser.usesTouch {
                        nativeKeyboardInputBar
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else if engineMode == .nativeWebKit && nativeBrowser.chromeCollapsed && !isEditingAddress {
                        collapsedNativeBottomBar
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else {
                        mobileChromeBottomBar
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
            }
        }
        .onChange(of: browser.dialog) { _, dialog in
            promptAnswer = dialog?.initial ?? ""
        }
        .onChange(of: nativeBrowser.dialog?.id) { _, _ in
            promptAnswer = nativeBrowser.dialog?.initial ?? ""
        }
        .alert(browser.dialog?.title ?? "Website message",
               isPresented: Binding(get: { engineMode == .sharedChrome && browser.dialog != nil }, set: { _ in }),
               presenting: browser.dialog) { dialog in
            if dialog.kind == "prompt" {
                TextField("Response", text: $promptAnswer)
            }
            if dialog.kind != "alert" {
                Button("Cancel", role: .cancel) { browser.answer(dialog, accept: false) }
            }
            Button(dialog.kind == "beforeunload" ? "Leave Page" : "OK") {
                browser.answer(dialog, accept: true, text: dialog.kind == "prompt" ? promptAnswer : nil)
            }
        } message: { dialog in
            Text(dialog.message)
        }
        .alert(nativeBrowser.dialog?.title ?? "Website message",
               isPresented: Binding(get: { engineMode == .nativeWebKit && nativeBrowser.dialog != nil }, set: { _ in }),
               presenting: nativeBrowser.dialog) { dialog in
            if dialog.kind == "prompt" {
                TextField("Response", text: $promptAnswer)
            }
            if dialog.kind != "alert" {
                Button("Cancel", role: .cancel) { nativeBrowser.resolveDialog(accept: false) }
            }
            Button("OK") {
                nativeBrowser.resolveDialog(accept: true, text: dialog.kind == "prompt" ? promptAnswer : nil)
            }
        } message: { dialog in
            Text(dialog.message)
        }
        .sheet(isPresented: $showTabSwitcher) {
            RemoteBrowserTabSwitcherSheet(
                tabs: activePageState.tabs,
                onSelect: { tab in
                    if engineMode == .nativeWebKit {
                        nativeBrowser.switchTab(id: tab.id)
                    } else {
                        browser.switchTab(tab)
                    }
                    showTabSwitcher = false
                },
                onCloseTab: { tab in
                    if engineMode == .nativeWebKit {
                        nativeBrowser.closeTab(id: tab.id)
                    } else {
                        browser.closeTab(tab)
                    }
                },
                onNewTab: {
                    if engineMode == .nativeWebKit {
                        _ = nativeBrowser.openNewTab(url: nil)
                    } else {
                        browser.newTab()
                    }
                    showTabSwitcher = false
                    beginAddressEditing(newTab: true)
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $shareURL) { item in
            BrowserActivitySheet(url: item.url)
        }
        .onChange(of: browser.page.focusedInput) { _, focused in
            guard engineMode == .sharedChrome else { return }
            if browser.usesTouch {
                showKeyboardBar = focused?.token != nil && !isEditingAddress
                return
            }
            guard let focused else { return }
            isPasswordEntry = focused.isPassword
            if !showKeyboardBar {
                withAnimation(.snappy(duration: 0.2)) {
                    showKeyboardBar = true
                }
            }
            focusKeyboardField()
        }
        .task(id: viewportSize) {
            guard engineMode == .sharedChrome, browser.usesTouch, viewportSize.width > 0, viewportSize.height > 0 else { return }
            do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
            browser.resize(to: viewportSize, scale: displayScale)
        }
        .task(id: nativeTaskKey) {
            guard engineMode == .nativeWebKit else { return }
            let tunnel: VPSBrowserTunnel
            if let customNativeTunnel {
                tunnel = customNativeTunnel
            } else if let remote, let sshTunnel = remote.makeVPSBrowserTunnel(credential: credential) {
                tunnel = sshTunnel
            } else {
                if canSwitchToSharedChrome {
                    engineMode = .sharedChrome
                }
                return
            }
            let url = pendingNativeURL
            let cookies = pendingNativeCookies
            pendingNativeURL = nil
            pendingNativeCookies = []
            await nativeBrowser.start(tunnel: tunnel, initialURL: url, seedCookies: cookies)
        }
        .task(id: sharedChromeTaskKey) {
            guard engineMode == .sharedChrome else { return }
            let transport: any JSONMessageTransport
            if let customTransport {
                transport = customTransport
            } else if let remote, let ssh = remote.makeHermesScreenTransport(credential: credential) {
                transport = ssh
            } else {
                browser.fail("This workspace needs a paired SSH device key to open the VPS browser.")
                return
            }
            // Wait at most one layout tick for GeometryReader when viewportSize is unset.
            if viewportSize.width < 100 {
                try? await Task.sleep(for: .milliseconds(16))
            }
            let size = viewportSize.width >= 100 ? viewportSize : UIScreen.main.bounds.size
            let viewport = RemoteBrowserViewport(
                width: max(320, Int(round(size.width))),
                height: max(160, Int(round(size.height))),
                scale: displayScale
            )
            let handoffURL = pendingChromeURL
            let handoffCookies = pendingChromeCookies
            pendingChromeURL = nil
            pendingChromeCookies = []
            await browser.run(
                transport,
                viewport: viewport,
                preferTouch: !desktopRequested,
                handoffURL: handoffURL,
                handoffCookies: handoffCookies
            )
        }
    }

    private var nativeTaskKey: String {
        engineMode == .nativeWebKit ? "native-\(nativeGeneration.uuidString)" : "inactive"
    }

    private var sharedChromeTaskKey: String {
        engineMode == .sharedChrome ? "chrome-\(browser.id.uuidString)" : "inactive"
    }

    // MARK: - Viewport Areas

    private var nativeViewportArea: some View {
        ZStack {
            if let tab = nativeBrowser.activeTab, !tab.url.isEmpty {
                NativeVPSWebViewContainer(webView: tab.webView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("native-browser-webview")
            } else if !nativeBrowser.isStarting {
                NativeBrowserStartView(
                    onOpenURL: { url in nativeBrowser.navigate(to: url) },
                    onSwitchToSharedChrome: canSwitchToSharedChrome ? { switchToSharedChrome() } : nil
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if nativeBrowser.isStarting {
                ZStack {
                    Color(uiColor: .systemBackground)
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.regular)
                        Text("Connecting VPS tunnel…")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("remote-browser-status")
                    }
                    .padding(24)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var sharedChromeViewportArea: some View {
        // Full-bleed mobile viewport surface
        GeometryReader { proxy in
            ZStack {
                if browser.usesTouch {
                    BrowserTouchSurface(browser: browser)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                } else {
                    RemoteBrowserSurfaceView(
                        videoTrack: browser.videoTrack,
                        fallbackImage: browser.fallbackImage,
                        isInteractive: browser.isInteractive,
                        frameSize: browser.fallbackImage?.size ?? browser.frameSize,
                        onTap: { point in
                            showTapPulse(at: point, in: proxy.size)
                            browser.tap(x: point.x, y: point.y)
                        },
                        onLongPress: { point in
                            browser.longPress(x: point.x, y: point.y)
                        },
                        onScroll: { point, delta in
                            browser.scroll(x: point.x, y: point.y, dx: delta.x, dy: delta.y)
                        },
                        onPullToRefresh: {
                            browser.reload()
                        }
                    )
                    .accessibilityIdentifier("remote-browser-surface")
                }

                if let tapIndicator {
                    Circle()
                        .fill(Color.accentColor.opacity(0.24))
                        .overlay {
                            Circle().strokeBorder(Color.accentColor.opacity(0.75), lineWidth: 1.5)
                        }
                        .frame(width: 34, height: 34)
                        .position(tapIndicator)
                        .allowsHitTesting(false)
                        .transition(.scale.combined(with: .opacity))
                }

                if !browser.hasVideoFrame {
                    connectingOverlay
                }
            }
            .onAppear {
                viewportSize = proxy.size
            }
            .onChange(of: proxy.size) { _, newSize in
                viewportSize = newSize
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Top Progress Strip

    private var topProgressStrip: some View {
        ZStack(alignment: .leading) {
            Color(uiColor: .systemBackground)
                .frame(height: 2)
            if engineMode == .nativeWebKit {
                if let tab = nativeBrowser.activeTab, tab.isLoading {
                    GeometryReader { geo in
                        Capsule()
                            .fill(ChatTheme.sidebarAccent)
                            .frame(width: max(24, geo.size.width * max(0.12, tab.estimatedProgress)), height: 2)
                            .animation(.easeOut(duration: 0.18), value: tab.estimatedProgress)
                    }
                    .frame(height: 2)
                }
            } else if browser.isLoading {
                GeometryReader { geo in
                    Capsule()
                        .fill(ChatTheme.sidebarAccent)
                        .frame(width: geo.size.width * 0.65, height: 2)
                        .transition(.opacity)
                }
                .frame(height: 2)
            }
        }
    }

    // MARK: - Collapsed Native Bottom Bar (Safari-style scroll collapse)

    private var collapsedNativeBottomBar: some View {
        Button {
            withAnimation(.snappy(duration: 0.22)) {
                nativeBrowser.switchTab(id: nativeBrowser.activeTabID ?? "")
            }
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(nativeBrowser.tunnelConnected ? Color.green : Color.orange)
                    .frame(width: 5, height: 5)
                if activePageState.isSecure {
                    Image(systemName: "lock.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                Text(activePageState.displayHost)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(Color(uiColor: .separator).opacity(0.4), lineWidth: 0.5)
            }
        }
        .buttonStyle(.plain)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Divider().opacity(0.45)
        }
    }

    // MARK: - Connecting Overlay

    private var connectingOverlay: some View {
        ZStack {
            Color(uiColor: .systemBackground)
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.regular)
                Text(browser.statusMessage)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("remote-browser-status")
            }
            .padding(24)
        }
    }

    // MARK: - Error State

    private func errorState(_ message: String) -> some View {
        NavigationStack {
            ContentUnavailableView {
                Label("VPS Browser Unavailable", systemImage: "globe.badge.chevron.backward")
            } description: {
                Text(message)
            } actions: {
                Button("Reconnect") {
                    if engineMode == .nativeWebKit {
                        nativeBrowser = NativeVPSBrowserSession(workspaceID: nativeWorkspaceID)
                        nativeGeneration = UUID()
                    } else {
                        browser = RemoteBrowserConnection()
                    }
                }
                .buttonStyle(.borderedProminent)
                if engineMode == .nativeWebKit && canSwitchToSharedChrome {
                    Button("Open Agent Chrome") { switchToSharedChrome() }
                        .buttonStyle(.bordered)
                } else if engineMode == .sharedChrome && canSwitchToNative {
                    Button("Use Native Browser") { switchToNativeBrowser() }
                        .buttonStyle(.bordered)
                } else if remote != nil && !desktopRequested {
                    Button("Show Desktop") { switchLayout() }
                        .buttonStyle(.bordered)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { closeQuietly() }
                }
            }
        }
    }

    private func touchKeyboardBar(_ input: RemoteBrowserFocusedInput) -> some View {
        HStack(spacing: 8) {
            Button("Previous field", systemImage: "chevron.up") {
                browser.pressKey("Tab", modifiers: ["Shift"], focus: input.token)
            }
            .frame(width: 44, height: 44)
            Button("Next field", systemImage: "chevron.down") {
                browser.pressKey("Tab", focus: input.token)
            }
            .frame(width: 44, height: 44)
            Spacer()
            Text(browser.page.displayHost)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            PasteButton(payloadType: String.self) { items in
                guard let text = items.first, browser.page.focusedInput?.token == input.token else { return }
                browser.typeText(text, sensitive: input.isPassword, focus: input.token)
            }
            .accessibilityIdentifier("browser-paste")
            .frame(width: 44, height: 44)
            Button("Hide keyboard", systemImage: "keyboard.chevron.compact.down") {
                dismissKeyboardBar()
                browser.blur(input.token)
            }
            .frame(width: 44, height: 44)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .background(.bar)
        .background {
            ChromeKeyboard(browser: browser, input: input)
                .id(input.token)
                .frame(width: 2, height: 2)
                .allowsHitTesting(false)
        }
    }

    // MARK: - Native Inline Keyboard & AutoFill Bar

    private var nativeKeyboardInputBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                Button {
                    isPasswordEntry.toggle()
                    focusKeyboardField()
                } label: {
                    Image(systemName: isPasswordEntry ? "key.fill" : "key")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(isPasswordEntry ? ChatTheme.sidebarAccent : .secondary)
                        .frame(width: 34, height: 34)
                        .background(
                            isPasswordEntry ? ChatTheme.sidebarAccent.opacity(0.16) : Color(uiColor: .secondarySystemFill),
                            in: Circle()
                        )
                }
                .accessibilityIdentifier("remote-browser-password-toggle")
                .accessibilityLabel(isPasswordEntry ? "Switch to text input" : "Switch to password AutoFill")

                Group {
                    if isPasswordEntry {
                        SecureField(keyboardPlaceholder, text: $keyboardText)
                            .textContentType(.password)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($passwordInputFocused)
                            .submitLabel(.send)
                            .onSubmit { submitKeyboardInput(pressEnter: true) }
                            .accessibilityIdentifier("remote-browser-password-field")
                    } else {
                        TextField(keyboardPlaceholder, text: $keyboardText)
                            .keyboardType(keyboardTypeForFocusedInput)
                            .textContentType(contentTypeForFocusedInput)
                            .textInputAutocapitalization(browser.page.focusedInput?.isEmail == true || browser.page.focusedInput?.isURL == true ? .never : .sentences)
                            .autocorrectionDisabled(browser.page.focusedInput?.isEmail == true || browser.page.focusedInput?.isURL == true)
                            .focused($textInputFocused)
                            .submitLabel(.send)
                            .onSubmit { submitKeyboardInput(pressEnter: true) }
                            .accessibilityIdentifier("remote-browser-text-field")
                    }
                }
                .font(.subheadline)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(uiColor: .tertiarySystemBackground), in: Capsule())
                .overlay {
                    Capsule().strokeBorder(Color(uiColor: .separator).opacity(0.45), lineWidth: 0.5)
                }

                Button {
                    browser.pressKey("BackSpace")
                } label: {
                    Image(systemName: "delete.left")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                }
                .accessibilityLabel("Backspace")

                Button {
                    if keyboardText.isEmpty {
                        browser.pressKey("Return")
                    } else {
                        submitKeyboardInput(pressEnter: true)
                    }
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(ChatTheme.sidebarAccent)
                }
                .accessibilityIdentifier("remote-browser-send-input")
                .accessibilityLabel("Send input")

                Button {
                    dismissKeyboardBar()
                } label: {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 32)
                }
                .accessibilityLabel("Hide keyboard")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial)
        }
    }

    private var keyboardPlaceholder: String {
        if let label = browser.page.focusedInput?.label, !label.isEmpty {
            return label
        }
        return isPasswordEntry ? "Password or AutoFill" : "Type into page…"
    }

    private var keyboardTypeForFocusedInput: UIKeyboardType {
        guard let focused = browser.page.focusedInput else { return .default }
        if focused.isEmail { return .emailAddress }
        if focused.isURL { return .URL }
        if focused.isNumeric { return .numbersAndPunctuation }
        return .default
    }

    private var contentTypeForFocusedInput: UITextContentType? {
        guard let focused = browser.page.focusedInput else { return nil }
        if focused.isEmail { return .emailAddress }
        if focused.isURL { return .URL }
        return nil
    }

    // MARK: - Mobile Chrome Bottom Bar

    private var mobileChromeBottomBar: some View {
        VStack(spacing: 8) {
            if isEditingAddress {
                omniboxEditorRow
            } else {
                omniboxDisplayRow
                chromeNavigationRow
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 9)
        .padding(.bottom, 8)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Divider().opacity(0.6)
        }
    }

    private var omniboxDisplayRow: some View {
        HStack(spacing: 8) {
            // Tappable Chrome-style omnibox pill
            HStack(spacing: 7) {
                Menu {
                    if engineMode == .nativeWebKit {
                        Label("Native · VPS Tunnel", systemImage: "bolt.shield.fill")
                        if canSwitchToSharedChrome {
                            Button("Switch to Agent Chrome", systemImage: "rectangle.connected.to.line.below") {
                                switchToSharedChrome()
                            }
                        }
                    } else {
                        Label(browser.transportBadgeLabel, systemImage: browser.usesWebRTC ? "bolt.horizontal.fill" : "network")
                        if canSwitchToNative {
                            Button("Switch to Native Browser", systemImage: "iphone") {
                                switchToNativeBrowser()
                            }
                        }
                        if remote != nil {
                            Button(desktopRequested ? "Use Phone Layout" : "Show Desktop", systemImage: desktopRequested ? "iphone" : "desktopcomputer") {
                                switchLayout()
                            }
                        }
                    }
                    Divider()
                    Button("Zoom In", systemImage: "plus.magnifyingglass") {
                        if engineMode == .nativeWebKit { nativeBrowser.adjustZoom("in") } else { browser.zoom("in") }
                    }
                    Button("Zoom Out", systemImage: "minus.magnifyingglass") {
                        if engineMode == .nativeWebKit { nativeBrowser.adjustZoom("out") } else { browser.zoom("out") }
                    }
                    Button("Reset Zoom", systemImage: "1.magnifyingglass") {
                        if engineMode == .nativeWebKit { nativeBrowser.adjustZoom("reset") } else { browser.zoom("reset") }
                    }
                    if let currentURL = URL(string: activePageState.url), !activePageState.url.isEmpty {
                        Divider()
                        Button("Copy URL", systemImage: "doc.on.doc") {
                            UIPasteboard.general.string = currentURL.absoluteString
                        }
                        Button("Share…", systemImage: "square.and.arrow.up") {
                            shareURL = IdentifiableBrowserURL(url: currentURL)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill((engineMode == .nativeWebKit ? nativeBrowser.tunnelConnected : browser.isInteractive) ? Color.green : Color.orange)
                            .frame(width: 6, height: 6)
                        Image(systemName: activePageState.isSecure ? "lock.fill" : "globe")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
                .accessibilityIdentifier("remote-browser-tunnel-menu")

                Button {
                    beginAddressEditing()
                } label: {
                    Text(engineMode == .nativeWebKit && activePageState.url.isEmpty ? "Search or enter website" : activePageState.displayHost)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(engineMode == .nativeWebKit && activePageState.url.isEmpty ? .secondary : .primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("remote-browser-omnibox")

                Button {
                    if engineMode == .nativeWebKit {
                        nativeBrowser.reloadOrStop()
                    } else {
                        browser.reload()
                    }
                } label: {
                    Image(systemName: engineMode == .nativeWebKit && nativeBrowser.activeTab?.isLoading == true ? "xmark" : "arrow.clockwise")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                }
                .accessibilityIdentifier("remote-browser-reload")
                .accessibilityLabel("Reload")
            }
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .frame(height: 40)
            .background(Color(uiColor: .secondarySystemBackground), in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(Color(uiColor: .separator).opacity(0.45), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
        }
    }

    private var omniboxEditorRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                TextField("Search or enter website", text: $addressDraft)
                    .font(.subheadline)
                    .keyboardType(.webSearch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($addressFocused)
                    .onSubmit { commitAddressNavigation() }
                    .accessibilityIdentifier("remote-browser-address-input")

                if !addressDraft.isEmpty {
                    Button {
                        addressDraft = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(Color(uiColor: .secondarySystemBackground), in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 1)
                    .allowsHitTesting(false)
            }

            Button("Cancel") {
                isEditingAddress = false
                addressFocused = false
            }
            .font(.subheadline.weight(.medium))
            .accessibilityIdentifier("remote-browser-address-cancel")
        }
    }

    private var chromeNavigationRow: some View {
        HStack(spacing: 0) {
            chromeToolbarButton(systemImage: "chevron.left", label: "Back", id: "remote-browser-back", enabled: activePageState.canGoBack) {
                if engineMode == .nativeWebKit { nativeBrowser.goBack() } else { browser.goBack() }
            }

            chromeToolbarButton(systemImage: "chevron.right", label: "Forward", id: "remote-browser-forward", enabled: activePageState.canGoForward) {
                if engineMode == .nativeWebKit { nativeBrowser.goForward() } else { browser.goForward() }
            }

            if engineMode == .nativeWebKit || browser.usesTouch {
                chromeToolbarButton(systemImage: "square.and.arrow.up", label: "Share", id: "remote-browser-share",
                                    enabled: activePageState.url.hasPrefix("http")) {
                    if let url = URL(string: activePageState.url) { shareURL = IdentifiableBrowserURL(url: url) }
                }
            } else {
                chromeToolbarButton(
                    systemImage: showKeyboardBar ? "keyboard.fill" : "keyboard",
                    label: "Keyboard",
                    id: "remote-browser-keyboard",
                    enabled: browser.isInteractive,
                    active: showKeyboardBar
                ) {
                    toggleKeyboardBar()
                }
            }

            // Chrome mobile tab counter button
            Button {
                showTabSwitcher = true
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.85), lineWidth: 1.6)
                        .frame(width: 22, height: 22)
                    Text("\(max(1, activePageState.tabs.count))")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)
                }
                .frame(maxWidth: .infinity, minHeight: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("remote-browser-tabs")
            .accessibilityLabel("Tabs (\(max(1, activePageState.tabs.count)))")

            // Quiet close button (returns to chat without auto-sending)
            chromeToolbarButton(systemImage: "xmark", label: "Close", id: "remote-browser-close", enabled: true) {
                closeQuietly()
            }

            // One-tap Done pill (returns to chat and tells the agent to continue)
            Button {
                finishAndNotifyAgent()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.bold))
                    Text("Done")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(ChatTheme.background)
                .padding(.horizontal, 13)
                .frame(height: 32)
                .background(ChatTheme.sidebarAccent, in: Capsule())
                .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .padding(.leading, 4)
            .accessibilityIdentifier("remote-browser-done")
        }
    }

    private func chromeToolbarButton(
        systemImage: String,
        label: String,
        id: String,
        enabled: Bool,
        active: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(active ? ChatTheme.sidebarAccent : (enabled ? .primary : .secondary.opacity(0.35)))
                .frame(maxWidth: .infinity, minHeight: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityIdentifier(id)
        .accessibilityLabel(label)
    }

    // MARK: - Actions

    private func beginAddressEditing(newTab: Bool = false) {
        dismissKeyboardBar()
        let currentURL = activePageState.url
        addressDraft = newTab || currentURL == "about:blank" ? "" : currentURL
        isEditingAddress = true
        Task { @MainActor in
            addressFocused = true
        }
    }

    private func commitAddressNavigation() {
        let draft = addressDraft
        isEditingAddress = false
        addressFocused = false
        guard let normalized = RemoteBrowserAddressFormatter.normalizedInput(draft) else { return }
        if engineMode == .nativeWebKit {
            nativeBrowser.navigate(to: normalized)
        } else {
            browser.navigate(to: normalized)
        }
    }

    private func toggleKeyboardBar() {
        if showKeyboardBar {
            dismissKeyboardBar()
        } else {
            isEditingAddress = false
            addressFocused = false
            withAnimation(.snappy(duration: 0.2)) {
                showKeyboardBar = true
            }
            focusKeyboardField()
        }
    }

    private func focusKeyboardField() {
        Task { @MainActor in
            if isPasswordEntry {
                textInputFocused = false
                passwordInputFocused = true
            } else {
                passwordInputFocused = false
                textInputFocused = true
            }
        }
    }

    private func dismissKeyboardBar() {
        textInputFocused = false
        passwordInputFocused = false
        withAnimation(.snappy(duration: 0.18)) {
            showKeyboardBar = false
        }
    }

    private func submitKeyboardInput(pressEnter: Bool) {
        let value = keyboardText
        let sensitive = isPasswordEntry
        keyboardText = ""
        if !value.isEmpty {
            browser.typeText(value, sensitive: sensitive)
        }
        if pressEnter {
            browser.pressKey("Return")
        }
        if sensitive {
            dismissKeyboardBar()
        }
    }

    private func showTapPulse(at normalized: CGPoint, in size: CGSize) {
        let point = CGPoint(x: normalized.x * size.width, y: normalized.y * size.height)
        withAnimation(.easeOut(duration: 0.12)) {
            tapIndicator = point
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(220))
            withAnimation(.easeOut(duration: 0.18)) {
                if tapIndicator == point { tapIndicator = nil }
            }
        }
    }

    private func switchToSharedChrome() {
        guard !isClosing, canSwitchToSharedChrome else { return }
        isClosing = true
        dismissKeyboardBar()
        let currentURL = nativeBrowser.activeTab?.url ?? ""
        Task { @MainActor in
            let cookies = currentURL.hasPrefix("http") ? await nativeBrowser.exportCookies(for: currentURL) : []
            await nativeBrowser.stop()
            pendingChromeURL = currentURL.hasPrefix("http") ? currentURL : nil
            pendingChromeCookies = cookies
            browser = RemoteBrowserConnection()
            engineMode = .sharedChrome
            isClosing = false
        }
    }

    private func switchToNativeBrowser() {
        guard !isClosing, canSwitchToNative else { return }
        isClosing = true
        dismissKeyboardBar()
        let currentURL = browser.page.url
        Task { @MainActor in
            let cookies = currentURL.hasPrefix("http") ? await browser.fetchCookies(for: [currentURL]) : []
            await browser.closeSession(gracePeriod: .seconds(2))
            pendingNativeURL = currentURL.hasPrefix("http") ? URL(string: currentURL) : nil
            pendingNativeCookies = cookies
            nativeBrowser = NativeVPSBrowserSession(workspaceID: nativeWorkspaceID)
            nativeGeneration = UUID()
            engineMode = .nativeWebKit
            isClosing = false
        }
    }

    private func switchLayout() {
        guard !isClosing else { return }
        isClosing = true
        dismissKeyboardBar()
        Task { @MainActor in
            await browser.closeSession(gracePeriod: .seconds(2))
            desktopRequested.toggle()
            browser = RemoteBrowserConnection()
            isClosing = false
        }
    }

    private func closeQuietly() {
        guard !isClosing else { return }
        isClosing = true
        dismissKeyboardBar()
        Task { @MainActor in
            if engineMode == .nativeWebKit {
                await nativeBrowser.stop()
            } else {
                await browser.closeSession()
            }
            onDismissToChat()
            dismiss()
        }
    }

    private func finishAndNotifyAgent() {
        guard !isClosing else { return }
        isClosing = true
        dismissKeyboardBar()
        Task { @MainActor in
            if engineMode == .nativeWebKit {
                await nativeBrowser.stop()
            } else {
                await browser.closeSession()
            }
            onDoneNotifyAgent()
            dismiss()
        }
    }
}

// MARK: - Connection State & WebRTC/SSH Orchestrator

@MainActor
@Observable
final class RemoteBrowserConnection {
    let id = UUID()
    private(set) var isReady = false
    private(set) var isInteractive = false
    private(set) var isLoading = true
    private(set) var error: String?
    private(set) var statusMessage = "Connecting to VPS browser…"
    private(set) var page = RemoteBrowserPageState()
    private(set) var videoTrack: RTCVideoTrack?
    private(set) var fallbackImage: UIImage?
    private(set) var hasTouchFrame = false
    private(set) var usesWebRTC = false
    private(set) var usesTouch = false
    private(set) var dialog: RemoteBrowserDialog?
    private(set) var frameTabID: String?
    private(set) var frameSize = CGSize.zero

    var hasVideoFrame: Bool {
        videoTrack != nil || fallbackImage != nil || hasTouchFrame
    }

    var transportBadgeLabel: String {
        if usesTouch { return "Shared Chrome · Touch" }
        if usesWebRTC { return "VPS Chrome · WebRTC" }
        return "VPS Chrome · Tunnel"
    }

    @ObservationIgnored private var sender: AsyncStream<RemoteBrowserCommand>.Continuation?
    @ObservationIgnored private var frameSink: AsyncStream<RemoteBrowserEvent>.Continuation?
    @ObservationIgnored private let compositor = RemoteBrowserFrameCompositor()
    @ObservationIgnored private weak var touchSurface: BrowserTouchSurface.TouchView?
    @ObservationIgnored private var latestTouchImage: CGImage?
    @ObservationIgnored private var latestTouchTabID: String?
    @ObservationIgnored private var webrtcMedia: BrowserWebRTCMedia?
    @ObservationIgnored private var webrtcFallbackTask: Task<Void, Never>?
    @ObservationIgnored private var loadingResetTask: Task<Void, Never>?
    @ObservationIgnored private var closeGraceTask: Task<Void, Never>?
    @ObservationIgnored private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var cookieWaiters: [CheckedContinuation<[RemoteBrowserCookie], Never>] = []
    @ObservationIgnored private var pendingHandoffURL: String?
    @ObservationIgnored private var pendingHandoffCookies: [RemoteBrowserCookie] = []
    @ObservationIgnored private var closing = false
    @ObservationIgnored private var receivedReleaseEvent = false
    @ObservationIgnored private var closed = false

    func attachTouchSurface(_ view: BrowserTouchSurface.TouchView) {
        let isNew = touchSurface !== view
        touchSurface = view
        if isNew, let img = latestTouchImage {
            view.displayFrame(img, tabID: latestTouchTabID)
        }
    }

    func detachTouchSurface(_ view: BrowserTouchSurface.TouchView) {
        if touchSurface === view {
            touchSurface = nil
        }
    }

    func run(
        _ transport: any JSONMessageTransport,
        viewport: RemoteBrowserViewport,
        preferTouch: Bool,
        handoffURL: String? = nil,
        handoffCookies: [RemoteBrowserCookie] = []
    ) async {
        self.pendingHandoffURL = handoffURL
        self.pendingHandoffCookies = handoffCookies
        let (commands, sender) = AsyncStream.makeStream(of: RemoteBrowserCommand.self, bufferingPolicy: .bufferingOldest(256))
        let (frames, frameSink) = AsyncStream.makeStream(of: RemoteBrowserEvent.self, bufferingPolicy: .bufferingOldest(16))
        self.sender = sender
        self.frameSink = frameSink
        send(RemoteBrowserCommand(
            command: "open",
            mode: "native",
            viewport: viewport,
            // The card describes an existing tab. Never replay a one-time URL.
            touchVersion: preferTouch ? 1 : nil,
            frameEncoding: preferTouch ? "delta_webp" : nil
        ))
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.readStream(transport, frameSink: frameSink) }
            group.addTask { await self.writeStream(commands, to: transport) }
            group.addTask { await self.consumeFrames(frames) }
            group.addTask {
                do { try await Task.sleep(for: .seconds(35)) } catch { return }
                await self.checkReadiness()
            }
            while await group.next() != nil {
                if error != nil || closed || Task.isCancelled {
                    group.cancelAll()
                    break
                }
            }
        }
        teardown()
        await compositor.clear()
        await transport.close()
    }

    private nonisolated func readStream(
        _ transport: any JSONMessageTransport,
        frameSink: AsyncStream<RemoteBrowserEvent>.Continuation
    ) async {
        let decoder = JSONDecoder()
        var touchMode = false
        do {
            for try await raw in transport.incoming {
                let event = try decoder.decode(RemoteBrowserEvent.self, from: raw)
                if event.event == "opened" {
                    touchMode = event.mode == "touch_v1"
                }
                if event.event == "viewport_frame", touchMode {
                    frameSink.yield(event)
                    continue
                }
                let shouldStop = await self.handleControlEvent(event)
                if shouldStop { break }
            }
            await self.finishReadStream(errorMessage: nil)
        } catch {
            await self.finishReadStream(errorMessage: error.localizedDescription)
        }
    }

    private func handleControlEvent(_ event: RemoteBrowserEvent) async -> Bool {
        if closed { return true }
        await handle(event)
        return closed || (closing && event.event == "released")
    }

    private func finishReadStream(errorMessage: String?) {
        if let errorMessage {
            if !Task.isCancelled && !closed && !closing {
                fail(errorMessage)
            }
        } else if !Task.isCancelled && !closed && !closing {
            fail("The VPS browser connection closed.")
        }
        if closing {
            resumeReleaseWaiters()
        }
    }

    private func consumeFrames(_ frames: AsyncStream<RemoteBrowserEvent>) async {
        for await event in frames {
            if closed || closing { break }
            let output = await compositor.apply(event)
            if let id = event.frameID, !closing, !closed {
                send(RemoteBrowserCommand(command: "frame_ack", frameID: id))
            }
            guard let output, !closing, !closed else { continue }
            latestTouchImage = output.image
            latestTouchTabID = output.tabID
            touchSurface?.displayFrame(output.image, tabID: output.tabID)
            if !hasTouchFrame {
                hasTouchFrame = true
            }
            if isLoading {
                isLoading = false
            }
        }
    }

    private nonisolated func writeStream(
        _ commands: AsyncStream<RemoteBrowserCommand>,
        to transport: any JSONMessageTransport
    ) async {
        let encoder = JSONEncoder()
        do {
            for await command in commands {
                try await transport.send(encoder.encode(command))
                if command.command == "close" { break }
            }
        } catch {
            await self.handleWriteError(error.localizedDescription)
        }
    }

    private func handleWriteError(_ message: String) {
        if closing {
            resumeReleaseWaiters()
        } else if !Task.isCancelled && !closed {
            fail(message)
        }
    }

    private func checkReadiness() {
        if !isReady && !closed && !closing {
            fail("The VPS browser did not respond. Check the host connection and try again.")
        }
    }

    private func handle(_ event: RemoteBrowserEvent) async {
        guard error == nil, !closed else { return }
        if closing {
            if event.event == "released" {
                isInteractive = false
                receivedReleaseEvent = true
                resumeReleaseWaiters()
            }
            return
        }
        switch event.event {
        case "status":
            if let message = event.message, !message.isEmpty {
                statusMessage = message
            }
        case "cookies":
            let received = event.cookies ?? []
            let waiters = cookieWaiters
            cookieWaiters.removeAll()
            for waiter in waiters {
                waiter.resume(returning: received)
            }
        case "opened":
            isReady = true
            isInteractive = event.held == true
            usesTouch = event.mode == "touch_v1"
            if let viewport = event.viewport {
                frameSize = CGSize(width: viewport.width, height: viewport.height)
            }
            if let state = event.page {
                page = state
            }
            if !isInteractive {
                fail("Another device has control of Chrome. Reconnect when it’s free.")
            } else if usesTouch {
                statusMessage = "Opening Chrome…"
                if !pendingHandoffCookies.isEmpty {
                    var cmd = RemoteBrowserCommand(command: "set_cookies")
                    cmd.cookies = pendingHandoffCookies
                    pendingHandoffCookies = []
                    send(cmd)
                }
                if let handoffURL = pendingHandoffURL, !handoffURL.isEmpty {
                    pendingHandoffURL = nil
                    navigate(to: handoffURL)
                }
            } else if event.webrtcSupported == true {
                statusMessage = "Starting WebRTC stream…"
                await startWebRTC()
            } else if event.fallbackSupported == false {
                fail("The host could not start a browser stream.")
            } else {
                statusMessage = "Opening live viewport…"
                send(RemoteBrowserCommand(command: "start_fallback_stream"))
            }
        case "webrtc_answer":
            guard let sdp = event.sdp else { return }
            do {
                try await webrtcMedia?.acceptAnswer(sdp)
            } catch {
                fallbackFromWebRTC()
            }
        case "webrtc_state":
            if event.state == "connected" {
                webrtcFallbackTask?.cancel()
                usesWebRTC = true
                isLoading = false
            } else if event.state == "failed" {
                fallbackFromWebRTC()
            }
        case "webrtc_error":
            fallbackFromWebRTC()
        case "stream_mode":
            if event.mode == "mjpeg" {
                usesWebRTC = false
            }
        case "viewport_frame":
            defer {
                if usesTouch, let id = event.frameID {
                    send(RemoteBrowserCommand(command: "frame_ack", frameID: id))
                }
            }
            guard let b64 = event.data else { return }
            let decoded = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let data = Data(base64Encoded: b64), let image = UIImage(data: data) else { return nil }
                return image.preparingForDisplay() ?? image
            }.value
            guard let image = decoded, !closing, !closed else { return }
            frameTabID = event.tabID
            fallbackImage = image
            isLoading = false
        case "page_dialog":
            dialog = event.dialog
        case "dialog_closed":
            dialog = nil
        case "page_state":
            if let state = event.page {
                page = state
            }
            isLoading = false
        case "navigating":
            if let url = event.url, !url.isEmpty {
                page.url = url
            }
            pulseLoading()
        case "released":
            isInteractive = false
            receivedReleaseEvent = true
            resumeReleaseWaiters()
        case "error":
            fail(event.message ?? "Could not connect to the VPS browser.")
        default:
            break
        }
    }

    private func startWebRTC() async {
        let media = BrowserWebRTCMedia(
            onState: { [weak self] state in
                guard let self else { return }
                switch state {
                case .connected:
                    self.webrtcFallbackTask?.cancel()
                    self.usesWebRTC = true
                    self.isLoading = false
                case .failed:
                    self.fallbackFromWebRTC()
                default:
                    break
                }
            },
            onVideoTrack: { [weak self] track in
                guard let self else { return }
                self.videoTrack = track
                if track != nil {
                    self.isLoading = false
                }
            }
        )
        self.webrtcMedia = media
        // Automatic fallback to SSH MJPEG stream if UDP/ICE cannot connect within 5 seconds.
        webrtcFallbackTask?.cancel()
        webrtcFallbackTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, !Task.isCancelled, !self.usesWebRTC, !self.closed, !self.closing else { return }
            self.fallbackFromWebRTC()
        }
        do {
            let offer = try await media.createOffer()
            send(RemoteBrowserCommand(command: "webrtc_offer", sdp: offer))
        } catch {
            fallbackFromWebRTC()
        }
    }

    private func fallbackFromWebRTC() {
        webrtcFallbackTask?.cancel()
        webrtcFallbackTask = nil
        webrtcMedia?.close()
        webrtcMedia = nil
        usesWebRTC = false
        send(RemoteBrowserCommand(command: "start_fallback_stream"))
    }

    // MARK: - Browser Input & Navigation

    func tap(x: CGFloat, y: CGFloat) {
        sendInput(RemoteBrowserCommand(command: "tap", x: Double(x), y: Double(y)))
    }

    func longPress(x: CGFloat, y: CGFloat) {
        sendInput(RemoteBrowserCommand(command: "long_press", x: Double(x), y: Double(y)))
    }

    func scroll(x: CGFloat, y: CGFloat, dx: CGFloat, dy: CGFloat) {
        sendInput(RemoteBrowserCommand(command: "scroll", x: Double(x), y: Double(y), dx: Double(dx), dy: Double(dy)))
    }

    func resize(to size: CGSize, scale: CGFloat) {
        let viewport = RemoteBrowserViewport(width: Int(size.width.rounded()), height: Int(size.height.rounded()), scale: scale)
        sendInput(RemoteBrowserCommand(command: "resize", viewport: viewport))
    }

    func touch(_ phase: String, tab: String, points: [RemoteBrowserTouch], elapsed: Double) {
        sendInput(RemoteBrowserCommand(command: "touch", tabID: tab, phase: phase, points: points, elapsed: elapsed))
    }

    func answer(_ dialog: RemoteBrowserDialog, accept: Bool, text: String? = nil) {
        guard self.dialog == dialog else { return }
        self.dialog = nil
        var reply = RemoteBrowserCommand(command: "dialog_reply", text: text)
        reply.dialogID = dialog.id
        reply.accept = accept
        sendInput(reply)
    }

    func blur(_ token: String?) {
        sendInput(RemoteBrowserCommand(command: "blur", focusToken: token))
    }

    func typeText(_ text: String, sensitive: Bool = false, focus: String? = nil) {
        guard !text.isEmpty else { return }
        sendInput(RemoteBrowserCommand(command: "type_text", text: text, sensitive: sensitive, focusToken: focus))
    }

    func pressKey(_ key: String, count: Int? = nil, modifiers: [String]? = nil, focus: String? = nil) {
        sendInput(RemoteBrowserCommand(command: "press_key", key: key, count: count, modifiers: modifiers, focusToken: focus))
    }

    func navigate(to url: String) {
        page.url = url
        pulseLoading()
        send(RemoteBrowserCommand(command: "navigate", url: url))
    }

    func goBack() {
        pulseLoading()
        send(RemoteBrowserCommand(command: "back"))
    }

    func goForward() {
        pulseLoading()
        send(RemoteBrowserCommand(command: "forward"))
    }

    func reload() {
        pulseLoading()
        send(RemoteBrowserCommand(command: "reload"))
    }

    func newTab() {
        pulseLoading()
        send(RemoteBrowserCommand(command: "new_tab"))
    }

    func switchTab(_ tab: RemoteBrowserTab) {
        pulseLoading()
        send(RemoteBrowserCommand(command: "switch_tab", tabID: tab.id, index: tab.index))
    }

    func closeTab(_ tab: RemoteBrowserTab) {
        send(RemoteBrowserCommand(command: "close_tab", tabID: tab.id, index: tab.index))
    }

    func zoom(_ direction: String) {
        send(RemoteBrowserCommand(command: "zoom", direction: direction))
    }

    func fetchCookies(for urls: [String]) async -> [RemoteBrowserCookie] {
        guard usesTouch, isInteractive, !closed, !closing, !urls.isEmpty else { return [] }
        var cmd = RemoteBrowserCommand(command: "get_cookies")
        cmd.urls = urls
        send(cmd)
        return await withCheckedContinuation { continuation in
            cookieWaiters.append(continuation)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1.5))
                self?.resumeCookieWaiters(with: [])
            }
        }
    }

    private func resumeCookieWaiters(with cookies: [RemoteBrowserCookie]) {
        guard !cookieWaiters.isEmpty else { return }
        let waiters = cookieWaiters
        cookieWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: cookies)
        }
    }

    func closeSession(gracePeriod: Duration = .milliseconds(500)) async {
        guard !closed else { return }
        if closing {
            await waitForCloseGrace(gracePeriod: gracePeriod)
            return
        }
        closing = true
        isInteractive = false
        webrtcFallbackTask?.cancel()
        webrtcFallbackTask = nil
        loadingResetTask?.cancel()
        loadingResetTask = nil
        if sender != nil {
            send(RemoteBrowserCommand(command: "close"))
            await waitForCloseGrace(gracePeriod: gracePeriod)
        }
        closed = true
        teardown()
    }

    func fail(_ message: String) {
        guard error == nil else { return }
        error = message
        isLoading = false
        teardown()
    }

    private func waitForCloseGrace(gracePeriod: Duration) async {
        if closed || receivedReleaseEvent { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if closed || receivedReleaseEvent {
                    continuation.resume()
                    return
                }
                releaseWaiters.append(continuation)
                if closeGraceTask == nil {
                    closeGraceTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: gracePeriod)
                        self?.resumeReleaseWaiters()
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumeReleaseWaiters()
            }
        }
    }

    private func resumeReleaseWaiters() {
        closeGraceTask?.cancel()
        closeGraceTask = nil
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func pulseLoading() {
        isLoading = true
        loadingResetTask?.cancel()
        loadingResetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !Task.isCancelled else { return }
            self.isLoading = false
        }
    }

    private func sendInput(_ command: RemoteBrowserCommand) {
        guard isInteractive, !closed, !closing else { return }
        // Prefer low-latency WebRTC DataChannel when connected; fall back seamlessly to SSH JSON.
        if usesWebRTC, let encoded = try? JSONEncoder().encode(command),
           webrtcMedia?.sendInput(encoded) == true {
            return
        }
        send(command)
    }

    private func send(_ command: RemoteBrowserCommand) {
        guard !closed, (!closing || command.command == "close") else { return }
        if case .dropped = sender?.yield(command) {
            fail("The browser connection fell behind. Reconnect to continue in the same tab.")
        }
    }

    private func teardown() {
        dialog = nil
        webrtcFallbackTask?.cancel()
        webrtcFallbackTask = nil
        loadingResetTask?.cancel()
        loadingResetTask = nil
        resumeReleaseWaiters()
        resumeCookieWaiters(with: [])
        webrtcMedia?.close()
        webrtcMedia = nil
        frameSink?.finish()
        frameSink = nil
        sender?.finish()
        sender = nil
        latestTouchImage = nil
        latestTouchTabID = nil
    }
}

// MARK: - Native Viewport Surface (Metal WebRTC + Fallback Frame + Touch Gestures)

private struct RemoteBrowserSurfaceView: UIViewRepresentable {
    let videoTrack: RTCVideoTrack?
    let fallbackImage: UIImage?
    let isInteractive: Bool
    let frameSize: CGSize
    let onTap: (CGPoint) -> Void
    let onLongPress: (CGPoint) -> Void
    let onScroll: (CGPoint, CGPoint) -> Void
    let onPullToRefresh: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> BrowserSurfaceContainerView {
        let view = BrowserSurfaceContainerView()
        let coordinator = context.coordinator

        let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleTap(_:)))
        let longPress = UILongPressGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleLongPress(_:)))
        longPress.minimumPressDuration = 0.45
        let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        tap.require(toFail: pan)

        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(longPress)
        view.addGestureRecognizer(pan)
        return view
    }

    func updateUIView(_ uiView: BrowserSurfaceContainerView, context: Context) {
        context.coordinator.parent = self
        uiView.update(videoTrack: videoTrack, fallbackImage: fallbackImage)
    }

    static func dismantleUIView(_ uiView: BrowserSurfaceContainerView, coordinator: Coordinator) {
        uiView.detachTrack()
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: RemoteBrowserSurfaceView
        private var lastPanLocation: CGPoint?
        private var pullStartAtTop = false
        private var accumulatedPullY: CGFloat = 0

        init(parent: RemoteBrowserSurfaceView) {
            self.parent = parent
        }

        private func normalized(_ location: CGPoint, in view: UIView) -> CGPoint? {
            let rect = RemoteBrowserViewport.contentRect(for: parent.frameSize, in: view.bounds)
            guard rect.contains(location) else { return nil }
            return CGPoint(x: (location.x - rect.minX) / rect.width, y: (location.y - rect.minY) / rect.height)
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard parent.isInteractive, recognizer.state == .ended, let view = recognizer.view else { return }
            let loc = recognizer.location(in: view)
            if let point = normalized(loc, in: view) { parent.onTap(point) }
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard parent.isInteractive, recognizer.state == .began, let view = recognizer.view else { return }
            let loc = recognizer.location(in: view)
            if let point = normalized(loc, in: view) { parent.onLongPress(point) }
        }

        @objc func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard parent.isInteractive, let view = recognizer.view else { return }
            let loc = recognizer.location(in: view)
            switch recognizer.state {
            case .began:
                lastPanLocation = loc
                pullStartAtTop = loc.y < 120
                accumulatedPullY = 0
            case .changed:
                guard let prev = lastPanLocation else {
                    lastPanLocation = loc
                    return
                }
                let dx = prev.x - loc.x
                let dy = prev.y - loc.y
                lastPanLocation = loc
                if pullStartAtTop && dy < 0 {
                    accumulatedPullY += -dy
                }
                if abs(dx) >= 3 || abs(dy) >= 3, let point = normalized(loc, in: view) {
                    parent.onScroll(point, CGPoint(x: dx, y: dy))
                }
            case .ended:
                if pullStartAtTop && accumulatedPullY > 140 {
                    parent.onPullToRefresh()
                }
                lastPanLocation = nil
                pullStartAtTop = false
                accumulatedPullY = 0
            default:
                lastPanLocation = nil
                pullStartAtTop = false
                accumulatedPullY = 0
            }
        }
    }
}

private final class BrowserSurfaceContainerView: UIView {
    private let videoView: RTCMTLVideoView = {
        let view = RTCMTLVideoView(frame: .zero)
        view.videoContentMode = .scaleAspectFit
        view.backgroundColor = .clear
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()

    private let imageView: UIImageView = {
        let view = UIImageView(frame: .zero)
        view.contentMode = .scaleAspectFit
        view.clipsToBounds = true
        view.backgroundColor = .clear
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()

    private weak var attachedTrack: RTCVideoTrack?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .systemBackground
        clipsToBounds = true
        addSubview(imageView)
        addSubview(videoView)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
            videoView.leadingAnchor.constraint(equalTo: leadingAnchor),
            videoView.trailingAnchor.constraint(equalTo: trailingAnchor),
            videoView.topAnchor.constraint(equalTo: topAnchor),
            videoView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(videoTrack: RTCVideoTrack?, fallbackImage: UIImage?) {
        if attachedTrack !== videoTrack {
            attachedTrack?.remove(videoView)
            attachedTrack = videoTrack
            videoTrack?.add(videoView)
        }
        videoView.isHidden = videoTrack == nil
        imageView.isHidden = videoTrack != nil
        if videoTrack == nil {
            imageView.image = fallbackImage
        }
    }

    func detachTrack() {
        attachedTrack?.remove(videoView)
        attachedTrack = nil
    }
}

// MARK: - Native Chrome-Style Tab Switcher Sheet

private struct RemoteBrowserTabSwitcherSheet: View {
    let tabs: [RemoteBrowserTab]
    let onSelect: (RemoteBrowserTab) -> Void
    let onCloseTab: (RemoteBrowserTab) -> Void
    let onNewTab: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(tabs) { tab in
                    Button {
                        onSelect(tab)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: tab.active ? "globe.americas.fill" : "globe")
                                .font(.title3)
                                .foregroundStyle(tab.active ? Color.accentColor : .secondary)
                                .frame(width: 28)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(tab.title)
                                    .font(.subheadline.weight(tab.active ? .semibold : .regular))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(tab.displayHost)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if tab.active {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .swipeActions(edge: .trailing) {
                        if tabs.count > 1 {
                            Button(role: .destructive) {
                                onCloseTab(tab)
                            } label: {
                                Label("Close", systemImage: "xmark")
                            }
                        }
                    }
                }
            }
            .moonpoolList()
            .navigationTitle("VPS Tabs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("New Tab", systemImage: "plus") { onNewTab() }
                        .accessibilityIdentifier("remote-browser-new-tab")
                }
            }
        }
    }
}

private struct IdentifiableBrowserURL: Identifiable {
    let id = UUID()
    let url: URL
}

private struct BrowserActivitySheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
