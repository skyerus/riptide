import RiptideCore
import SwiftUI
import UIKit
@preconcurrency import WebRTC

struct HermesScreen: View {
    let remote: RemoteProfile?
    let credential: String
    let customTransport: (any JSONMessageTransport)?
    let onDismissToChat: () -> Void
    let onDoneNotifyAgent: () -> Void

    @State private var browser = RemoteBrowserConnection()
    @State private var isEditingAddress = false
    @State private var addressDraft = ""
    @State private var showKeyboardBar = false
    @State private var showTouchAutoFill = false
    @State private var touchAutoFillText = ""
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
    @FocusState private var touchAutoFillFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale

    init(
        remote: RemoteProfile,
        credential: String,
        onDismissToChat: @escaping () -> Void = {},
        onDoneNotifyAgent: @escaping () -> Void = {}
    ) {
        self.remote = remote
        self.credential = credential
        self.customTransport = nil
        self.onDismissToChat = onDismissToChat
        self.onDoneNotifyAgent = onDoneNotifyAgent
    }

    init(
        transport: any JSONMessageTransport,
        onDismissToChat: @escaping () -> Void = {},
        onDoneNotifyAgent: @escaping () -> Void = {}
    ) {
        self.remote = nil
        self.credential = ""
        self.customTransport = transport
        self.onDismissToChat = onDismissToChat
        self.onDoneNotifyAgent = onDoneNotifyAgent
    }

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground)
                .ignoresSafeArea()

            if let error = browser.error {
                errorState(error)
            } else {
                VStack(spacing: 0) {
                    topProgressStrip

                    sharedChromeViewportArea

                    if browser.usesTouch, showKeyboardBar, let input = browser.page.focusedInput {
                        touchKeyboardBar(input)
                    } else if showKeyboardBar && !browser.usesTouch {
                        nativeKeyboardInputBar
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
        .alert(browser.dialog?.title ?? "Website message",
               isPresented: Binding(get: { browser.dialog != nil }, set: { _ in }),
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
        .sheet(isPresented: $showTabSwitcher) {
            RemoteBrowserTabSwitcherSheet(
                tabs: browser.page.tabs,
                onSelect: { tab in
                    browser.switchTab(tab)
                    showTabSwitcher = false
                },
                onCloseTab: { tab in
                    browser.closeTab(tab)
                },
                onNewTab: {
                    browser.newTab()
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
            if browser.usesTouch {
                if focused?.token == nil {
                    showTouchAutoFill = false
                    touchAutoFillText = ""
                    touchAutoFillFocused = false
                }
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
            // Never resize Chrome while editing the native address bar — opening the omnibox
            // keyboard only shrinks the local container temporarily and shouldn't squish the page.
            guard browser.usesTouch, !isEditingAddress, !addressFocused,
                  viewportSize.width > 0, viewportSize.height > 0 else { return }
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard !isEditingAddress, !addressFocused else { return }
            browser.resize(to: viewportSize, scale: displayScale)
        }
        .task(id: browser.id) {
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
            await browser.run(
                transport,
                viewport: viewport,
                desktopLayout: desktopRequested
            )
        }
    }

    // MARK: - Viewport Area

    private var sharedChromeViewportArea: some View {
        // Full-bleed mobile viewport surface
        GeometryReader { proxy in
            ZStack {
                if browser.usesTouch {
                    BrowserTouchSurface(browser: browser)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                } else {
                    let currentFrameSize = browser.fallbackImage?.size ?? browser.frameSize
                    RemoteBrowserSurfaceView(
                        videoTrack: browser.videoTrack,
                        fallbackImage: browser.fallbackImage,
                        isInteractive: browser.isInteractive,
                        frameSize: currentFrameSize,
                        onTap: { point in
                            showTapPulse(at: point, in: proxy.size, frameSize: currentFrameSize)
                            browser.tap(x: point.x, y: point.y)
                        },
                        onLongPress: { point in
                            browser.longPress(x: point.x, y: point.y)
                        },
                        onPointerDown: { point in
                            browser.pointerDown(x: point.x, y: point.y)
                        },
                        onPointerMove: { point in
                            browser.pointerMove(x: point.x, y: point.y)
                        },
                        onPointerUp: { point in
                            browser.pointerUp(x: point.x, y: point.y)
                        },
                        onScroll: { point, delta in
                            browser.scroll(x: point.x, y: point.y, dx: delta.x, dy: delta.y)
                        },
                        onZoom: { direction in
                            browser.zoom(direction)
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
            if browser.isLoading {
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

    // MARK: - Connecting Overlay

    private var connectingOverlay: some View {
        RemoteBrowserSkeleton(statusMessage: browser.statusMessage)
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
                    browser = RemoteBrowserConnection()
                }
                .buttonStyle(.borderedProminent)
                if remote != nil && !desktopRequested {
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
        VStack(spacing: 0) {
            if showTouchAutoFill {
                HStack(spacing: 8) {
                    Image(systemName: "key.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Group {
                        if input.isPassword {
                            SecureField("AutoFill password", text: $touchAutoFillText)
                                .textContentType(.password)
                        } else {
                            TextField(input.isEmail ? "AutoFill email" : "AutoFill login", text: $touchAutoFillText)
                                .textContentType(input.isEmail ? .emailAddress : .username)
                                .keyboardType(input.isEmail ? .emailAddress : .default)
                        }
                    }
                    .font(.subheadline)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .focused($touchAutoFillFocused)
                    .onSubmit { commitTouchAutoFill(for: input) }
                    .accessibilityIdentifier("browser-autofill-field")

                    if !touchAutoFillText.isEmpty {
                        Button("Insert") {
                            commitTouchAutoFill(for: input)
                        }
                        .font(.subheadline.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .accessibilityIdentifier("browser-autofill-insert")
                    }
                    Button {
                        showTouchAutoFill = false
                        touchAutoFillText = ""
                        touchAutoFillFocused = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(uiColor: .secondarySystemBackground))
                Divider().opacity(0.6)
            }

            HStack(spacing: 8) {
                Button("Previous field", systemImage: "chevron.up") {
                    browser.pressKey("Tab", modifiers: ["Shift"], focus: input.token)
                }
                .frame(width: 40, height: 44)
                Button("Next field", systemImage: "chevron.down") {
                    browser.pressKey("Tab", focus: input.token)
                }
                .frame(width: 40, height: 44)
                Spacer()
                Text(browser.page.displayHost)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if input.isPassword || input.isEmail || input.kind == "text" {
                    Button("Passwords", systemImage: "key.fill") {
                        withAnimation(.snappy(duration: 0.18)) {
                            showTouchAutoFill.toggle()
                        }
                        if showTouchAutoFill {
                            Task { @MainActor in touchAutoFillFocused = true }
                        } else {
                            touchAutoFillFocused = false
                        }
                    }
                    .foregroundStyle(showTouchAutoFill ? ChatTheme.sidebarAccent : .primary)
                    .accessibilityIdentifier("browser-autofill")
                    .frame(width: 40, height: 44)
                }
                PasteButton(payloadType: String.self) { items in
                    guard let text = items.first, browser.page.focusedInput?.token == input.token else { return }
                    browser.typeText(text, sensitive: input.isPassword, focus: input.token)
                }
                .accessibilityIdentifier("browser-paste")
                .frame(width: 40, height: 44)
                Button("Hide keyboard", systemImage: "keyboard.chevron.compact.down") {
                    dismissKeyboardBar()
                    browser.blur(input.token)
                }
                .frame(width: 40, height: 44)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .background(.bar)
            .background {
                if !showTouchAutoFill {
                    ChromeKeyboard(browser: browser, input: input)
                        .id(input.token)
                        .frame(width: 2, height: 2)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private func commitTouchAutoFill(for input: RemoteBrowserFocusedInput) {
        let value = touchAutoFillText
        touchAutoFillText = ""
        showTouchAutoFill = false
        touchAutoFillFocused = false
        guard !value.isEmpty, browser.page.focusedInput?.token == input.token else { return }
        browser.typeText(value, sensitive: input.isPassword, focus: input.token)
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
                    browser.pressKey("Tab")
                } label: {
                    Image(systemName: "arrow.right.to.line")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 32)
                }
                .accessibilityLabel("Next field")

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
                        submitKeyboardInput(pressEnter: false)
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
                    Label(browser.transportBadgeLabel, systemImage: browser.usesWebRTC ? "bolt.horizontal.fill" : "network")
                    if remote != nil {
                        Button(desktopRequested ? "Use Phone Layout" : "Show Desktop", systemImage: desktopRequested ? "iphone" : "desktopcomputer") {
                            switchLayout()
                        }
                    }
                    Divider()
                    Button("Zoom In", systemImage: "plus.magnifyingglass") { browser.zoom("in") }
                    Button("Zoom Out", systemImage: "minus.magnifyingglass") { browser.zoom("out") }
                    Button("Reset Zoom", systemImage: "1.magnifyingglass") { browser.zoom("reset") }
                    if let currentURL = URL(string: browser.page.url), !browser.page.url.isEmpty {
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
                            .fill(browser.isInteractive ? Color.green : Color.orange)
                            .frame(width: 6, height: 6)
                        Image(systemName: browser.page.isSecure ? "lock.fill" : "globe")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
                .accessibilityIdentifier("remote-browser-tunnel-menu")

                Button {
                    beginAddressEditing()
                } label: {
                    Text(browser.page.displayHost)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("remote-browser-omnibox")

                Button {
                    browser.reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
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
            chromeToolbarButton(systemImage: "chevron.left", label: "Back", id: "remote-browser-back", enabled: browser.page.canGoBack) {
                browser.goBack()
            }

            chromeToolbarButton(systemImage: "chevron.right", label: "Forward", id: "remote-browser-forward", enabled: browser.page.canGoForward) {
                browser.goForward()
            }

            if browser.usesTouch {
                chromeToolbarButton(systemImage: "square.and.arrow.up", label: "Share", id: "remote-browser-share",
                                    enabled: browser.page.url.hasPrefix("http")) {
                    if let url = URL(string: browser.page.url) { shareURL = IdentifiableBrowserURL(url: url) }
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
                    Text("\(max(1, browser.page.tabs.count))")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)
                }
                .frame(maxWidth: .infinity, minHeight: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("remote-browser-tabs")
            .accessibilityLabel("Tabs (\(max(1, browser.page.tabs.count)))")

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
        addressDraft = newTab || browser.page.url == "about:blank" ? "" : browser.page.url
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
        browser.navigate(to: normalized)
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
        touchAutoFillFocused = false
        showTouchAutoFill = false
        touchAutoFillText = ""
        isPasswordEntry = false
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

    private func showTapPulse(at normalized: CGPoint, in size: CGSize, frameSize: CGSize) {
        let rect = RemoteBrowserViewport.contentRect(for: frameSize, in: CGRect(origin: .zero, size: size))
        let point = CGPoint(x: rect.minX + normalized.x * rect.width, y: rect.minY + normalized.y * rect.height)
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
            await browser.closeSession()
            onDismissToChat()
            dismiss()
        }
    }

    private func finishAndNotifyAgent() {
        guard !isClosing else { return }
        isClosing = true
        dismissKeyboardBar()
        Task { @MainActor in
            await browser.closeSession()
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
        if usesTouch { return "Shared Chrome" }
        if usesWebRTC { return "Native Chrome · WebRTC" }
        return "Native Chrome · Stream"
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
        desktopLayout: Bool = false,
        handoffURL: String? = nil,
        handoffCookies: [RemoteBrowserCookie] = []
    ) async {
        self.pendingHandoffURL = handoffURL
        self.pendingHandoffCookies = handoffCookies
        let (commands, sender) = AsyncStream.makeStream(of: RemoteBrowserCommand.self, bufferingPolicy: .bufferingOldest(256))
        let (frames, frameSink) = AsyncStream.makeStream(of: RemoteBrowserEvent.self, bufferingPolicy: .unbounded)
        self.sender = sender
        self.frameSink = frameSink
        send(RemoteBrowserCommand(
            command: "open",
            mode: "native",
            layout: desktopLayout ? "desktop" : "mobile",
            viewport: viewport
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
            // Ack on decode start so the server's 3-frame pipeline overlaps capture/encode
            // with client decode/composite without starving scroll frame rate.
            if let id = event.frameID, !closing, !closed {
                send(RemoteBrowserCommand(command: "frame_ack", frameID: id))
            }
            let output = await compositor.apply(event)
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
                if let activeID = state.tabs.first(where: \.active)?.id {
                    frameTabID = activeID
                }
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
            } else if event.state == "failed" || event.state == "disconnected" || event.state == "closed" {
                fallbackFromWebRTC()
            }
        case "webrtc_error":
            fallbackFromWebRTC()
        case "stream_mode":
            if event.mode == "mjpeg" || event.mode == "delta_webp" {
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
                if let activeID = state.tabs.first(where: \.active)?.id {
                    frameTabID = activeID
                }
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
        videoTrack = nil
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

    func pointerDown(x: CGFloat, y: CGFloat) {
        sendInput(RemoteBrowserCommand(command: "pointer_down", x: Double(x), y: Double(y)))
    }

    func pointerMove(x: CGFloat, y: CGFloat) {
        sendInput(RemoteBrowserCommand(command: "pointer_move", x: Double(x), y: Double(y)))
    }

    func pointerUp(x: CGFloat, y: CGFloat) {
        sendInput(RemoteBrowserCommand(command: "pointer_up", x: Double(x), y: Double(y)))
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

    @ObservationIgnored private let inputEncoder = JSONEncoder()

    private func sendInput(_ command: RemoteBrowserCommand) {
        guard isInteractive, !closed, !closing else { return }
        // Mobile touch_v1 always uses strict FIFO ordered SSH delivery so tap/scroll
        // phases never race out of order; desktop X11 WebRTC uses its DataChannel.
        if !usesTouch, usesWebRTC, let encoded = try? inputEncoder.encode(command),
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
    let onPointerDown: (CGPoint) -> Void
    let onPointerMove: (CGPoint) -> Void
    let onPointerUp: (CGPoint) -> Void
    let onScroll: (CGPoint, CGPoint) -> Void
    let onZoom: (String) -> Void
    let onPullToRefresh: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> BrowserSurfaceContainerView {
        let view = BrowserSurfaceContainerView()
        let coordinator = context.coordinator

        let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleTap(_:)))
        let longPress = UILongPressGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleLongPress(_:)))
        longPress.minimumPressDuration = 0.28
        longPress.allowableMovement = 14
        let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        let pinch = UIPinchGestureRecognizer(target: coordinator, action: #selector(Coordinator.handlePinch(_:)))

        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(longPress)
        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(pinch)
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
        private var pendingScrollDX: CGFloat = 0
        private var pendingScrollDY: CGFloat = 0
        private var lastScrollSentAt: CFTimeInterval = 0
        private var longPressStartLocation: CGPoint?
        private var longPressStartPoint: CGPoint?
        private var lastPointerPoint: CGPoint?
        private var isDraggingPointer = false
        private var lastPointerMoveAt: CFTimeInterval = 0
        private var pinchAccumulator: CGFloat = 1.0
        private var cachedRectBounds: CGRect = .zero
        private var cachedRectFrameSize: CGSize = .zero
        private var cachedContentRect: CGRect = .zero

        init(parent: RemoteBrowserSurfaceView) {
            self.parent = parent
        }

        private func normalized(_ location: CGPoint, in view: UIView) -> CGPoint? {
            if cachedRectBounds != view.bounds || cachedRectFrameSize != parent.frameSize {
                cachedRectBounds = view.bounds
                cachedRectFrameSize = parent.frameSize
                cachedContentRect = RemoteBrowserViewport.contentRect(for: parent.frameSize, in: view.bounds)
            }
            let rect = cachedContentRect
            guard rect.contains(location) else { return nil }
            return CGPoint(x: (location.x - rect.minX) / rect.width, y: (location.y - rect.minY) / rect.height)
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard parent.isInteractive, recognizer.state == .ended, let view = recognizer.view else { return }
            let loc = recognizer.location(in: view)
            if let point = normalized(loc, in: view) { parent.onTap(point) }
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard parent.isInteractive, let view = recognizer.view else { return }
            let loc = recognizer.location(in: view)
            switch recognizer.state {
            case .began:
                guard let point = normalized(loc, in: view) else { return }
                longPressStartLocation = loc
                longPressStartPoint = point
                lastPointerPoint = point
                isDraggingPointer = false
                lastPointerMoveAt = 0
            case .changed:
                guard let startLoc = longPressStartLocation, let startPoint = longPressStartPoint else { return }
                let point = normalized(loc, in: view) ?? lastPointerPoint ?? startPoint
                if !isDraggingPointer {
                    if hypot(loc.x - startLoc.x, loc.y - startLoc.y) >= 8 {
                        isDraggingPointer = true
                        parent.onPointerDown(startPoint)
                        parent.onPointerMove(point)
                        lastPointerPoint = point
                        lastPointerMoveAt = CACurrentMediaTime()
                    }
                    return
                }
                let now = CACurrentMediaTime()
                if now - lastPointerMoveAt >= 1.0 / 60.0 - 0.001 {
                    lastPointerMoveAt = now
                    lastPointerPoint = point
                    parent.onPointerMove(point)
                }
            case .ended:
                if isDraggingPointer {
                    let point = normalized(loc, in: view) ?? lastPointerPoint ?? longPressStartPoint
                    if let point { parent.onPointerUp(point) }
                } else if let startPoint = longPressStartPoint {
                    parent.onLongPress(startPoint)
                }
                resetLongPressState()
            case .cancelled, .failed:
                if isDraggingPointer, let point = lastPointerPoint ?? longPressStartPoint {
                    parent.onPointerUp(point)
                }
                resetLongPressState()
            default:
                break
            }
        }

        private func resetLongPressState() {
            longPressStartLocation = nil
            longPressStartPoint = nil
            lastPointerPoint = nil
            isDraggingPointer = false
        }

        @objc func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
            guard parent.isInteractive else { return }
            switch recognizer.state {
            case .began:
                pinchAccumulator = 1.0
            case .changed:
                pinchAccumulator *= recognizer.scale
                recognizer.scale = 1.0
                if pinchAccumulator >= 1.22 {
                    pinchAccumulator = 1.0
                    parent.onZoom("in")
                } else if pinchAccumulator <= 0.82 {
                    pinchAccumulator = 1.0
                    parent.onZoom("out")
                }
            default:
                pinchAccumulator = 1.0
            }
        }

        @objc func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard parent.isInteractive, let view = recognizer.view else { return }
            let loc = recognizer.location(in: view)
            switch recognizer.state {
            case .began:
                lastPanLocation = loc
                pullStartAtTop = loc.y < 120
                accumulatedPullY = 0
                pendingScrollDX = 0
                pendingScrollDY = 0
                lastScrollSentAt = 0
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
                pendingScrollDX += dx
                pendingScrollDY += dy
                let now = CACurrentMediaTime()
                if now - lastScrollSentAt >= 1.0 / 60.0 - 0.001,
                   (abs(pendingScrollDX) >= 3 || abs(pendingScrollDY) >= 3),
                   let point = normalized(loc, in: view) {
                    let sendDX = pendingScrollDX
                    let sendDY = pendingScrollDY
                    pendingScrollDX = 0
                    pendingScrollDY = 0
                    lastScrollSentAt = now
                    parent.onScroll(point, CGPoint(x: sendDX, y: sendDY))
                }
            case .ended:
                if (abs(pendingScrollDX) >= 3 || abs(pendingScrollDY) >= 3),
                   let point = normalized(loc, in: view) {
                    parent.onScroll(point, CGPoint(x: pendingScrollDX, y: pendingScrollDY))
                }
                if pullStartAtTop && accumulatedPullY > 140 {
                    parent.onPullToRefresh()
                }
                lastPanLocation = nil
                pullStartAtTop = false
                accumulatedPullY = 0
                pendingScrollDX = 0
                pendingScrollDY = 0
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
