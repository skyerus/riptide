import Foundation
import Network
import RiptideCore
import SwiftUI
import UIKit
@preconcurrency import WebKit

/// Multi-tab native `WKWebView` session routed through the paired VPS via a
/// local loopback-only SOCKS5 proxy (`VPSBrowserTunnel`). Provides true 1:1
/// iOS scrolling, pinch-zoom, text selection, Password AutoFill, swipe-back,
/// and pull-to-refresh while keeping all network traffic on the VPS.
@MainActor
@Observable
final class NativeVPSBrowserSession: NSObject {
    struct Tab: Identifiable {
        let id: String
        let webView: WKWebView
        var title: String
        var url: String
        var canGoBack: Bool
        var canGoForward: Bool
        var isLoading: Bool
        var estimatedProgress: Double
        var isSecure: Bool

        var displayHost: String {
            RemoteBrowserAddressFormatter.displayHost(for: url) ?? (title.isEmpty ? "New Tab" : title)
        }
    }

    struct Dialog: Identifiable {
        let id = UUID()
        let kind: String // "alert", "confirm", "prompt"
        let host: String
        let message: String
        let initial: String
        let onDecision: @MainActor (Bool, String?) -> Void

        var title: String { host.isEmpty ? "Website message" : host }
    }

    private(set) var isStarting = true
    private(set) var tunnelConnected = false
    private(set) var error: String?
    private(set) var tabs: [Tab] = []
    private(set) var activeTabID: String?
    private(set) var dialog: Dialog?
    private(set) var chromeCollapsed = false

    private let workspaceID: UUID
    private var tunnel: VPSBrowserTunnel?
    private var dataStore: WKWebsiteDataStore?
    private var observations: [String: [NSKeyValueObservation]] = [:]
    private var lastScrollOffsetY: CGFloat = 0

    init(workspaceID: UUID) {
        self.workspaceID = workspaceID
        super.init()
    }

    var activeTab: Tab? {
        guard let activeTabID else { return tabs.first }
        return tabs.first(where: { $0.id == activeTabID }) ?? tabs.first
    }

    var pageState: RemoteBrowserPageState {
        let current = activeTab
        return RemoteBrowserPageState(
            url: current?.url ?? "",
            title: current?.title ?? "",
            canGoBack: current?.canGoBack ?? false,
            canGoForward: current?.canGoForward ?? false,
            tabs: tabs.enumerated().map { idx, tab in
                RemoteBrowserTab(
                    id: tab.id,
                    index: idx,
                    title: tab.title.isEmpty ? tab.displayHost : tab.title,
                    url: tab.url,
                    active: tab.id == activeTabID
                )
            }
        )
    }

    func start(
        tunnel: VPSBrowserTunnel,
        initialURL: URL? = nil,
        seedCookies: [RemoteBrowserCookie] = []
    ) async {
        self.tunnel = tunnel
        isStarting = true
        error = nil
        do {
            let port = try await tunnel.start()
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                throw VPSBrowserTunnel.TunnelError.notStarted
            }
            let store = WKWebsiteDataStore(forIdentifier: workspaceID)
            let proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: .ipv4(.loopback), port: nwPort))
            store.proxyConfigurations = [proxy]
            self.dataStore = store
            if !seedCookies.isEmpty {
                await applyCookies(seedCookies, to: store)
            }
            tunnelConnected = true
            isStarting = false
            if tabs.isEmpty {
                openNewTab(url: initialURL)
            } else if let initialURL {
                navigate(to: initialURL.absoluteString)
            }
        } catch {
            isStarting = false
            tunnelConnected = false
            self.error = error.localizedDescription
        }
    }

    func stop() async {
        for (_, obs) in observations {
            obs.forEach { $0.invalidate() }
        }
        observations.removeAll()
        for tab in tabs {
            tab.webView.stopLoading()
            tab.webView.navigationDelegate = nil
            tab.webView.uiDelegate = nil
            tab.webView.scrollView.delegate = nil
        }
        tabs.removeAll()
        activeTabID = nil
        dialog = nil
        let activeTunnel = tunnel
        tunnel = nil
        tunnelConnected = false
        await activeTunnel?.stop()
    }

    func openNewTab(url: URL? = nil, configuration: WKWebViewConfiguration? = nil) -> WKWebView? {
        guard let dataStore else { return nil }
        let config = configuration ?? WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        config.allowsInlineMediaPlayback = true
        config.defaultWebpagePreferences.preferredContentMode = .mobile

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsLinkPreview = true
        webView.isOpaque = false
        webView.backgroundColor = .systemBackground
        webView.scrollView.backgroundColor = .systemBackground
        webView.scrollView.keyboardDismissMode = .interactive
        webView.scrollView.delegate = self

        let refresh = UIRefreshControl()
        refresh.addTarget(self, action: #selector(handlePullToRefresh(_:)), for: .valueChanged)
        webView.scrollView.refreshControl = refresh

        let id = UUID().uuidString
        let tab = Tab(
            id: id,
            webView: webView,
            title: "",
            url: url?.absoluteString ?? "",
            canGoBack: false,
            canGoForward: false,
            isLoading: url != nil,
            estimatedProgress: url != nil ? 0.1 : 0,
            isSecure: url?.scheme?.lowercased() == "https"
        )
        tabs.append(tab)
        activeTabID = id
        chromeCollapsed = false
        installObservers(for: id, webView: webView)

        if let url {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    @discardableResult
    func openNewTab(url: URL? = nil) -> String? {
        guard openNewTab(url: url, configuration: nil) != nil else { return nil }
        return activeTabID
    }

    func switchTab(id: String) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        activeTabID = id
        chromeCollapsed = false
    }

    func closeTab(id: String) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let removed = tabs.remove(at: index)
        observations.removeValue(forKey: id)?.forEach { $0.invalidate() }
        removed.webView.stopLoading()
        removed.webView.navigationDelegate = nil
        removed.webView.uiDelegate = nil
        removed.webView.scrollView.delegate = nil
        if tabs.isEmpty {
            _ = openNewTab(url: nil)
        } else if activeTabID == id {
            let nextIndex = min(index, tabs.count - 1)
            activeTabID = tabs[nextIndex].id
        }
    }

    func navigate(to raw: String) {
        guard let normalized = RemoteBrowserAddressFormatter.normalizedInput(raw),
              let url = URL(string: normalized) else { return }
        if let tab = activeTab {
            tab.webView.load(URLRequest(url: url))
        } else {
            _ = openNewTab(url: url)
        }
        chromeCollapsed = false
    }

    func goBack() {
        activeTab?.webView.goBack()
    }

    func goForward() {
        activeTab?.webView.goForward()
    }

    func reloadOrStop() {
        guard let tab = activeTab else { return }
        if tab.isLoading {
            tab.webView.stopLoading()
        } else {
            tab.webView.reload()
        }
    }

    func adjustZoom(_ direction: String) {
        guard let webView = activeTab?.webView else { return }
        switch direction {
        case "in":
            webView.pageZoom = min(2.5, webView.pageZoom + 0.15)
        case "out":
            webView.pageZoom = max(0.5, webView.pageZoom - 0.15)
        default:
            webView.pageZoom = 1.0
        }
    }

    func exportCookies(for urlString: String) async -> [RemoteBrowserCookie] {
        guard let dataStore,
              let url = URL(string: urlString),
              let host = url.host?.lowercased(), !host.isEmpty else { return [] }
        let all = await dataStore.httpCookieStore.allCookies()
        return all.compactMap { cookie in
            let domain = cookie.domain.lowercased()
            let bare = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
            guard host == bare || host.hasSuffix("." + bare) else { return nil }
            let sameSite: String? = switch cookie.sameSitePolicy {
            case .sameSiteStrict: "Strict"
            case .sameSiteLax: "Lax"
            default: nil
            }
            return RemoteBrowserCookie(
                name: cookie.name,
                value: cookie.value,
                domain: cookie.domain,
                path: cookie.path,
                secure: cookie.isSecure,
                httpOnly: cookie.isHTTPOnly,
                expires: cookie.expiresDate?.timeIntervalSince1970,
                sameSite: sameSite
            )
        }
    }

    func applyCookies(_ cookies: [RemoteBrowserCookie], to store: WKWebsiteDataStore? = nil) async {
        guard let targetStore = store ?? dataStore else { return }
        for item in cookies {
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: item.name,
                .value: item.value,
                .domain: item.domain,
                .path: item.path.isEmpty ? "/" : item.path,
            ]
            if item.secure {
                props[.secure] = "TRUE"
            }
            if let expires = item.expires, expires > 0 {
                props[.expires] = Date(timeIntervalSince1970: expires)
            }
            if let httpCookie = HTTPCookie(properties: props) {
                await targetStore.httpCookieStore.setCookie(httpCookie)
            }
        }
    }

    @objc private func handlePullToRefresh(_ control: UIRefreshControl) {
        activeTab?.webView.reload()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            control.endRefreshing()
        }
    }

    private func installObservers(for id: String, webView: WKWebView) {
        let sync: @MainActor (NativeVPSBrowserSession) -> Void = { session in
            guard let index = session.tabs.firstIndex(where: { $0.id == id }) else { return }
            let wv = session.tabs[index].webView
            session.tabs[index].title = wv.title ?? ""
            session.tabs[index].url = wv.url?.absoluteString ?? session.tabs[index].url
            session.tabs[index].canGoBack = wv.canGoBack
            session.tabs[index].canGoForward = wv.canGoForward
            session.tabs[index].isLoading = wv.isLoading
            session.tabs[index].estimatedProgress = wv.estimatedProgress
            session.tabs[index].isSecure = wv.hasOnlySecureContent || (wv.url?.scheme?.lowercased() == "https")
            if !wv.isLoading {
                wv.scrollView.refreshControl?.endRefreshing()
            }
        }

        let obs: [NSKeyValueObservation] = [
            webView.observe(\.title, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in if let self { sync(self) } }
            },
            webView.observe(\.url, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in if let self { sync(self) } }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in if let self { sync(self) } }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in if let self { sync(self) } }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in if let self { sync(self) } }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in if let self { sync(self) } }
            },
            webView.observe(\.hasOnlySecureContent, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in if let self { sync(self) } }
            },
        ]
        observations[id] = obs
    }

    func resolveDialog(accept: Bool, text: String? = nil) {
        let current = dialog
        dialog = nil
        current?.onDecision(accept, text)
    }
}

// MARK: - WKNavigationDelegate, WKUIDelegate & Scroll Collapsing

extension NativeVPSBrowserSession: WKNavigationDelegate, WKUIDelegate, UIScrollViewDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.scrollView.refreshControl?.endRefreshing()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        webView.scrollView.refreshControl?.endRefreshing()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        webView.scrollView.refreshControl?.endRefreshing()
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil {
            return openNewTab(url: navigationAction.request.url, configuration: configuration)
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor () -> Void
    ) {
        dialog = Dialog(
            kind: "alert",
            host: frame.securityOrigin.host,
            message: message,
            initial: "",
            onDecision: { _, _ in completionHandler() }
        )
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (Bool) -> Void
    ) {
        dialog = Dialog(
            kind: "confirm",
            host: frame.securityOrigin.host,
            message: message,
            initial: "",
            onDecision: { ok, _ in completionHandler(ok) }
        )
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (String?) -> Void
    ) {
        dialog = Dialog(
            kind: "prompt",
            host: frame.securityOrigin.host,
            message: prompt,
            initial: defaultText ?? "",
            onDecision: { ok, text in completionHandler(ok ? (text ?? "") : nil) }
        )
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        lastScrollOffsetY = scrollView.contentOffset.y
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView.isTracking || scrollView.isDragging else { return }
        let y = scrollView.contentOffset.y
        let delta = y - lastScrollOffsetY
        if y <= 16 {
            if chromeCollapsed {
                withAnimation(.snappy(duration: 0.22)) { chromeCollapsed = false }
            }
        } else if delta > 24 && !chromeCollapsed {
            withAnimation(.snappy(duration: 0.22)) { chromeCollapsed = true }
            lastScrollOffsetY = y
        } else if delta < -18 && chromeCollapsed {
            withAnimation(.snappy(duration: 0.22)) { chromeCollapsed = false }
            lastScrollOffsetY = y
        }
    }
}

// MARK: - SwiftUI WebView Host Container

struct NativeVPSWebViewContainer: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> UIView {
        let host = UIView()
        host.backgroundColor = .systemBackground
        attach(webView, to: host)
        return host
    }

    func updateUIView(_ host: UIView, context: Context) {
        if host.subviews.first !== webView {
            host.subviews.forEach { $0.removeFromSuperview() }
            attach(webView, to: host)
        }
    }

    private func attach(_ webView: WKWebView, to host: UIView) {
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            webView.topAnchor.constraint(equalTo: host.topAnchor),
            webView.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
    }
}

// MARK: - Instant New Tab Start Surface (Zero Blank Screen)

struct NativeBrowserStartView: View {
    let onOpenURL: (String) -> Void
    let onSwitchToSharedChrome: (() -> Void)?

    private let shortcuts: [(title: String, host: String, url: String, icon: String)] = [
        ("Google", "google.com", "https://www.google.com", "magnifyingglass"),
        ("GitHub", "github.com", "https://github.com", "chevron.left.forwardslash.chevron.right"),
        ("Gmail", "mail.google.com", "https://mail.google.com", "envelope.fill"),
        ("Supabase", "supabase.com", "https://supabase.com/dashboard", "bolt.fill"),
    ]

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                Spacer(minLength: 48)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 16)], spacing: 18) {
                    ForEach(shortcuts, id: \.url) { item in
                        Button {
                            onOpenURL(item.url)
                        } label: {
                            VStack(spacing: 8) {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .fill(Color(uiColor: .secondarySystemBackground))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .strokeBorder(Color(uiColor: .separator).opacity(0.4), lineWidth: 0.5)
                                    }
                                    .frame(width: 58, height: 58)
                                    .overlay {
                                        Image(systemName: item.icon)
                                            .font(.system(size: 20, weight: .medium))
                                            .foregroundStyle(.primary)
                                    }
                                Text(item.title)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("native-browser-shortcut-\(item.title.lowercased())")
                    }
                }
                .padding(.horizontal, 28)

                if let onSwitchToSharedChrome {
                    Button {
                        onSwitchToSharedChrome()
                    } label: {
                        Label("Open Agent’s Chrome Tab", systemImage: "rectangle.connected.to.line.below")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(Color(uiColor: .secondarySystemBackground), in: Capsule())
                            .overlay {
                                Capsule()
                                    .strokeBorder(Color(uiColor: .separator).opacity(0.45), lineWidth: 0.5)
                            }
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 8)
                    .accessibilityIdentifier("native-browser-open-shared-chrome")
                }
            }
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemBackground))
    }
}
