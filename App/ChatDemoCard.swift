import AVKit
import RiptideCore
import SwiftUI
import UIKit
import WebKit

/// Native iOS inline demo stage rendered inside Riptide chat transcripts for ```demo blocks.
/// Supports interactive HTML5/Canvas/SVG sandboxes, native AVKit MP4/MOV video playback,
/// crisp standalone vector SVGs, multi-view segmented switching, and native fullscreen expansion.
struct ChatDemoCardView: View {
    let demo: DemoArtifact
    var mediaLoader: (@Sendable (UUID) async throws -> DemoAssetPayload)? = nil

    @State private var selectedItemID: String
    @State private var showingFullscreen = false
    @State private var reloadToken = 0
    @State private var exportURL: URL?

    init(demo: DemoArtifact, mediaLoader: (@Sendable (UUID) async throws -> DemoAssetPayload)? = nil) {
        self.demo = demo
        self.mediaLoader = mediaLoader
        self._selectedItemID = State(initialValue: demo.items.first?.id ?? "")
    }

    private var activeItem: DemoItem {
        demo.items.first(where: { $0.id == selectedItemID }) ?? demo.items[0]
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(alignment: .leading, spacing: 10) {
            headerRow

            if demo.items.count > 1 {
                Picker("Demo view", selection: $selectedItemID) {
                    ForEach(demo.items) { item in
                        Text(item.label).tag(item.id)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("demo-card-\(demo.id)-picker")
            }

            DemoItemStageView(
                demoID: demo.id,
                item: activeItem,
                mediaLoader: mediaLoader,
                fullscreen: false,
                reloadToken: reloadToken,
                onExportURLReady: { url in exportURL = url }
            )
            .id("\(activeItem.id)-\(reloadToken)")
            .frame(maxWidth: .infinity)
            .frame(height: inlineStageHeight(for: activeItem))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(ChatTheme.border.opacity(0.8), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }

            if let caption = demo.caption {
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ChatTheme.surface, in: shape)
        .overlay {
            shape
                .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("demo-card-\(demo.id)")
        .fullScreenCover(isPresented: $showingFullscreen) {
            DemoFullscreenSheet(
                demo: demo,
                selectedItemID: $selectedItemID,
                mediaLoader: mediaLoader
            )
        }
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 11) {
            RiptideIcon(glyph: demoGlyph(for: activeItem.kind), size: 15, weight: 1.6)
                .foregroundStyle(ChatTheme.sidebarAccent)
                .frame(width: 28, height: 28)
                .background(ChatTheme.sidebarAccent.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(ChatTheme.sidebarAccent.opacity(0.22), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }

            VStack(alignment: .leading, spacing: 2) {
                Text(demo.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(ChatTheme.ink)
                    .lineLimit(1)
                if let subtitle = demo.subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(ChatTheme.muted)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let badge = demo.badge {
                Text(badge)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(ChatTheme.muted)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(ChatTheme.background.opacity(0.55), in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
                    .lineLimit(1)
            }

            Button {
                showingFullscreen = true
            } label: {
                RiptideIcon(glyph: .expand, size: 14, weight: 1.6)
                    .foregroundStyle(ChatTheme.ink.opacity(0.84))
                    .frame(width: 32, height: 32)
                    .background(ChatTheme.background.opacity(0.55), in: Circle())
                    .overlay {
                        Circle()
                            .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Expand \(demo.title)")
            .accessibilityIdentifier("demo-card-\(demo.id)-expand")
        }
    }

    private func demoGlyph(for kind: DemoItemKind) -> RiptideGlyph {
        switch kind {
        case .html: .canvas
        case .video: .video
        case .svg: .vector
        }
    }

    private func inlineStageHeight(for item: DemoItem) -> CGFloat {
        if let height = item.preferredHeight {
            return CGFloat(min(max(height, 180), 420))
        }
        if let ratio = item.aspectRatio, ratio > 0 {
            let estimatedWidth: CGFloat = 330
            return min(max(estimatedWidth / CGFloat(ratio), 200), 380)
        }
        switch item.kind {
        case .html: return 320
        case .video: return 280
        case .svg: return 280
        }
    }
}

// MARK: - Fullscreen Showcase

private struct DemoFullscreenSheet: View {
    let demo: DemoArtifact
    @Binding var selectedItemID: String
    let mediaLoader: (@Sendable (UUID) async throws -> DemoAssetPayload)?

    @Environment(\.dismiss) private var dismiss
    @State private var reloadToken = 0
    @State private var exportURL: URL?

    private var activeItem: DemoItem {
        demo.items.first(where: { $0.id == selectedItemID }) ?? demo.items[0]
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if demo.items.count > 1 {
                    Picker("Demo view", selection: $selectedItemID) {
                        ForEach(demo.items) { item in
                            Text(item.label).tag(item.id)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .accessibilityIdentifier("demo-fullscreen-picker")
                }

                DemoItemStageView(
                    demoID: demo.id,
                    item: activeItem,
                    mediaLoader: mediaLoader,
                    fullscreen: true,
                    reloadToken: reloadToken,
                    onExportURLReady: { url in exportURL = url }
                )
                .id("fullscreen-\(activeItem.id)-\(reloadToken)")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Color(red: 0.05, green: 0.05, blue: 0.065).ignoresSafeArea())
            .preferredColorScheme(.dark)
            .navigationTitle(demo.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    if activeItem.kind == .html {
                        Button("Reload", systemImage: "arrow.clockwise") {
                            reloadToken += 1
                        }
                        .accessibilityIdentifier("demo-fullscreen-reload")
                    }
                    if let exportURL {
                        ShareLink(item: exportURL) {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                        .accessibilityIdentifier("demo-fullscreen-share")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("demo-fullscreen-done")
                }
            }
            .accessibilityIdentifier("demo-fullscreen-\(demo.id)")
        }
    }
}

// MARK: - Per-Item Stage Loader & Renderer

private struct DemoItemStageView: View {
    let demoID: String
    let item: DemoItem
    let mediaLoader: (@Sendable (UUID) async throws -> DemoAssetPayload)?
    let fullscreen: Bool
    let reloadToken: Int
    var onExportURLReady: ((URL?) -> Void)? = nil

    @State private var state: LoadState = .loading
    @State private var retryCount = 0

    private enum LoadState {
        case loading
        case html(String, URL?)
        case svg(String, URL?)
        case video(URL)
        case failed(String)
    }

    private struct LoadKey: Equatable {
        let itemID: String
        let hasLoader: Bool
        let retryCount: Int
    }

    var body: some View {
        ZStack {
            Color(red: 0.06, green: 0.06, blue: 0.075)

            switch state {
            case .loading:
                VStack(spacing: 8) {
                    ProgressView()
                        .tint(.white.opacity(0.8))
                    Text("Loading \(item.label.lowercased())…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("demo-stage-loading-\(item.id)")

            case .html(let document, _):
                SandboxedDemoWebView(
                    html: document,
                    allowZoom: fullscreen,
                    allowScroll: fullscreen
                )
                .accessibilityIdentifier("demo-stage-html-\(item.id)")

            case .svg(let document, _):
                SandboxedDemoWebView(
                    html: document,
                    allowZoom: fullscreen,
                    allowScroll: fullscreen
                )
                .accessibilityIdentifier("demo-stage-svg-\(item.id)")

            case .video(let url):
                DemoVideoStage(
                    url: url,
                    autoplay: item.autoplay,
                    loop: item.loop,
                    muted: item.muted || item.autoplay
                )
                .accessibilityIdentifier("demo-stage-video-\(item.id)")

            case .failed(let message):
                VStack(spacing: 10) {
                    Image(systemName: item.kind.systemImage)
                        .font(.title3)
                        .foregroundStyle(ChatTheme.muted)
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(ChatTheme.muted)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                    Button("Retry", systemImage: "arrow.clockwise") {
                        retryCount += 1
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("demo-stage-retry-\(item.id)")
                }
                .accessibilityIdentifier("demo-stage-error-\(item.id)")
            }
        }
        .task(id: LoadKey(itemID: item.id, hasLoader: mediaLoader != nil, retryCount: retryCount)) {
            await loadContent()
        }
    }

    private func loadContent() async {
        switch item.source {
        case .inlineHTML(let rawHTML):
            let doc = DemoArtifact.sandboxedHTMLDocument(for: rawHTML)
            let export = await Task.detached(priority: .utility) {
                try? await DemoAssetCache.shared.writeInlineExport(
                    id: "\(demoID)-\(item.id)",
                    data: Data(rawHTML.utf8),
                    fileExtension: "html"
                )
            }.value
            guard !Task.isCancelled else { return }
            state = .html(doc, export)
            onExportURLReady?(export)

        case .inlineSVG(let rawSVG):
            let doc = DemoArtifact.sandboxedSVGDocument(for: rawSVG)
            let export = await Task.detached(priority: .utility) {
                try? await DemoAssetCache.shared.writeInlineExport(
                    id: "\(demoID)-\(item.id)",
                    data: Data(rawSVG.utf8),
                    fileExtension: "svg"
                )
            }.value
            guard !Task.isCancelled else { return }
            state = .svg(doc, export)
            onExportURLReady?(export)

        case .remoteVideo(let url):
            state = .video(url)
            onExportURLReady?(url)

        case .stagedAsset(let assetID, let mimeType, _, let expectedSHA):
            guard let mediaLoader else {
                state = .loading
                return
            }
            state = .loading
            do {
                let cached = try await DemoAssetCache.shared.load(
                    assetID: assetID,
                    expectedMIMEType: mimeType,
                    expectedSHA256: expectedSHA,
                    fetcher: mediaLoader
                )
                guard !Task.isCancelled else { return }
                switch item.kind {
                case .html:
                    guard let rawHTML = String(data: cached.data, encoding: .utf8), !rawHTML.isEmpty else {
                        state = .failed("This HTML demo couldn’t be decoded.")
                        onExportURLReady?(nil)
                        return
                    }
                    state = .html(DemoArtifact.sandboxedHTMLDocument(for: rawHTML), cached.fileURL)
                    onExportURLReady?(cached.fileURL)
                case .svg:
                    guard let rawSVG = String(data: cached.data, encoding: .utf8), !rawSVG.isEmpty else {
                        state = .failed("This SVG graphic couldn’t be decoded.")
                        onExportURLReady?(nil)
                        return
                    }
                    state = .svg(DemoArtifact.sandboxedSVGDocument(for: rawSVG), cached.fileURL)
                    onExportURLReady?(cached.fileURL)
                case .video:
                    state = .video(cached.fileURL)
                    onExportURLReady?(cached.fileURL)
                }
            } catch {
                guard !Task.isCancelled else { return }
                state = .failed(error.localizedDescription)
                onExportURLReady?(nil)
            }
        }
    }
}

// MARK: - Sandboxed Offline WKWebView

private struct SandboxedDemoWebView: UIViewRepresentable {
    let html: String
    let allowZoom: Bool
    let allowScroll: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.bounces = false
        webView.scrollView.isScrollEnabled = allowScroll
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.scrollView.showsHorizontalScrollIndicator = false
        if allowZoom {
            webView.scrollView.minimumZoomScale = 1.0
            webView.scrollView.maximumZoomScale = 6.0
        }
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        context.coordinator.loadedHTML = html
        webView.loadHTMLString(html, baseURL: nil)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        webView.scrollView.isScrollEnabled = allowScroll
        if context.coordinator.loadedHTML != html {
            context.coordinator.loadedHTML = html
            context.coordinator.hasCompletedInitialLoad = false
            webView.loadHTMLString(html, baseURL: nil)
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.loadHTMLString("", baseURL: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var loadedHTML = ""
        var hasCompletedInitialLoad = false

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
            // Only permit the initial in-memory HTML document load (`about:blank` / `.other`).
            if navigationAction.targetFrame?.isMainFrame == true,
               !hasCompletedInitialLoad,
               navigationAction.navigationType == .other,
               navigationAction.request.url?.absoluteString == "about:blank" {
                return .allow
            }
            return .cancel
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            hasCompletedInitialLoad = true
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            nil
        }
    }
}

// MARK: - Native AVPlayerViewController

private struct DemoVideoStage: View {
    let url: URL
    let autoplay: Bool
    let loop: Bool
    let muted: Bool

    @State private var hasStartedPlayback = false
    @State private var playTrigger = 0

    var body: some View {
        ZStack {
            NativeDemoVideoPlayer(
                url: url,
                autoplay: autoplay,
                loop: loop,
                muted: muted,
                playTrigger: playTrigger,
                onPlaybackStarted: { hasStartedPlayback = true }
            )

            if !autoplay && !hasStartedPlayback {
                Button {
                    hasStartedPlayback = true
                    playTrigger += 1
                } label: {
                    Image(systemName: "play.fill")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.white)
                        .offset(x: 2)
                        .frame(width: 58, height: 58)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay {
                            Circle()
                                .strokeBorder(.white.opacity(0.24), lineWidth: 0.75)
                        }
                        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Play video")
                .accessibilityIdentifier("demo-video-play-overlay")
            }
        }
    }
}

private struct NativeDemoVideoPlayer: UIViewControllerRepresentable {
    let url: URL
    let autoplay: Bool
    let loop: Bool
    let muted: Bool
    let playTrigger: Int
    let onPlaybackStarted: @MainActor @Sendable () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.showsPlaybackControls = true
        controller.allowsPictureInPicturePlayback = true
        controller.entersFullScreenWhenPlaybackBegins = false
        controller.exitsFullScreenWhenPlaybackEnds = false
        controller.videoGravity = .resizeAspect
        controller.view.backgroundColor = .clear
        context.coordinator.configure(
            controller: controller,
            url: url,
            autoplay: autoplay,
            loop: loop,
            muted: muted,
            onPlaybackStarted: onPlaybackStarted
        )
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if context.coordinator.currentURL != url || context.coordinator.currentLoop != loop {
            context.coordinator.configure(
                controller: controller,
                url: url,
                autoplay: autoplay,
                loop: loop,
                muted: muted,
                onPlaybackStarted: onPlaybackStarted
            )
        }
        if context.coordinator.lastPlayTrigger != playTrigger {
            context.coordinator.lastPlayTrigger = playTrigger
            if playTrigger > 0 {
                context.coordinator.play()
            }
        }
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: Coordinator) {
        coordinator.teardown(controller: controller)
    }

    @MainActor
    final class Coordinator {
        var currentURL: URL?
        var currentLoop = false
        var lastPlayTrigger = 0
        private var looper: AVPlayerLooper?
        private var player: AVPlayer?
        private var rateObservation: NSKeyValueObservation?

        func configure(
            controller: AVPlayerViewController,
            url: URL,
            autoplay: Bool,
            loop: Bool,
            muted: Bool,
            onPlaybackStarted: @escaping @MainActor @Sendable () -> Void
        ) {
            teardown(controller: controller)
            currentURL = url
            currentLoop = loop

            let item = AVPlayerItem(url: url)
            if loop {
                let queuePlayer = AVQueuePlayer()
                queuePlayer.isMuted = muted
                queuePlayer.actionAtItemEnd = .none
                looper = AVPlayerLooper(player: queuePlayer, templateItem: item)
                player = queuePlayer
            } else {
                let singlePlayer = AVPlayer(playerItem: item)
                singlePlayer.isMuted = muted
                player = singlePlayer
            }
            rateObservation = player?.observe(\.rate, options: [.new]) { _, change in
                if (change.newValue ?? 0) > 0 {
                    Task { @MainActor in onPlaybackStarted() }
                }
            }
            controller.player = player
            if autoplay {
                player?.play()
            }
        }

        func play() {
            player?.play()
        }

        func teardown(controller: AVPlayerViewController) {
            rateObservation?.invalidate()
            rateObservation = nil
            player?.pause()
            looper?.disableLooping()
            looper = nil
            player = nil
            controller.player = nil
        }
    }
}
