import CoreGraphics
import RiptideCore
import SwiftUI
import UIKit
@preconcurrency import WebRTC

/// Touch coordinates belong to the displayed page, including while Chrome
/// resizes for the software keyboard or the phone changes orientation.
/// Supports Metal hardware-accelerated WebRTC video (60fps H.264) layered over
/// the instant initial/fallback image, plus 0ms predictive vertical scrolling.
struct BrowserTouchSurface: UIViewRepresentable {
    let browser: RemoteBrowserConnection

    func makeUIView(context: Context) -> TouchView {
        let view = TouchView(browser: browser)
        browser.attachTouchSurface(view)
        return view
    }

    func updateUIView(_ view: TouchView, context: Context) {
        browser.attachTouchSurface(view)
        view.setVideoTrack(browser.videoTrack)
        view.isUserInteractionEnabled = browser.isInteractive
    }

    static func dismantleUIView(_ view: TouchView, coordinator: ()) {
        view.cancelGesture()
        view.setVideoTrack(nil)
        view.browser.detachTouchSurface(view)
    }

    final class TouchView: UIView {
        let browser: RemoteBrowserConnection
        var tabID: String? {
            willSet { if newValue != tabID { cancelGesture() } }
        }

        private let contentContainer = UIView()
        private let imageView = UIImageView()
        private let videoView = RTCMTLVideoView()
        private var frameProxy: WebRTCFrameProxy?
        private weak var attachedTrack: RTCVideoTrack?
        private var videoFrameSize: CGSize = .zero
        private var hasRenderedWebRTCFrame = false
        private var isShowingVideo = false

        private var fingers: [UITouch: Int] = [:]
        private var startedAt: TimeInterval = 0
        private var lastMove: TimeInterval = 0
        private var lastSentPoints: [RemoteBrowserTouch] = []
        private var pageRect = CGRect.zero
        private var edge: UIRectEdge?
        private var edgeStart = CGPoint.zero

        // 0ms predictive vertical scroll state (shifts displayed frame immediately
        // on finger drag, then resets cleanly as Chrome's real frames arrive).
        private var dragStartPoint = CGPoint.zero
        private var lastDragY: CGFloat = 0
        private var isPredictiveScrolling = false
        private var predictedOffsetY: CGFloat = 0

        init(browser: RemoteBrowserConnection) {
            self.browser = browser
            super.init(frame: .zero)
            backgroundColor = .systemBackground
            clipsToBounds = true
            isMultipleTouchEnabled = true
            isUserInteractionEnabled = true
            accessibilityIdentifier = "remote-browser-surface"
            isAccessibilityElement = true
            accessibilityLabel = "Chrome page"
            accessibilityTraits = [.allowsDirectInteraction]
            setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            contentContainer.backgroundColor = .systemBackground
            contentContainer.clipsToBounds = true
            contentContainer.isUserInteractionEnabled = false
            addSubview(contentContainer)

            imageView.contentMode = .scaleAspectFit
            imageView.backgroundColor = .clear
            imageView.isUserInteractionEnabled = false
            contentContainer.addSubview(imageView)

            videoView.videoContentMode = .scaleAspectFit
            videoView.backgroundColor = .clear
            videoView.isUserInteractionEnabled = false
            contentContainer.addSubview(videoView)
            setShowingVideo(false)

            frameProxy = WebRTCFrameProxy { [weak self] size in
                self?.handleWebRTCFrameArrival(size: size)
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override var intrinsicContentSize: CGSize {
            CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // Update bounds/center without clobbering an active predictive transform.
            contentContainer.bounds = CGRect(origin: .zero, size: bounds.size)
            contentContainer.center = CGPoint(x: bounds.midX, y: bounds.midY)
            imageView.frame = contentContainer.bounds
            videoView.frame = contentContainer.bounds
        }

        /// Keep imageView (crisp 2x Retina WebP still) and videoView (60fps H.264 motion)
        /// strictly mutually exclusive so they can never stack or double-render.
        private func setShowingVideo(_ showVideo: Bool) {
            isShowingVideo = showVideo
            videoView.isHidden = !showVideo
            imageView.isHidden = showVideo
        }

        private var activeContentSize: CGSize? {
            if isShowingVideo && videoFrameSize.width > 0 && videoFrameSize.height > 0 {
                return videoFrameSize
            }
            if let size = imageView.image?.size, size.width > 0, size.height > 0 {
                return size
            }
            if hasRenderedWebRTCFrame && videoFrameSize.width > 0 && videoFrameSize.height > 0 {
                return videoFrameSize
            }
            if browser.frameSize.width > 0 && browser.frameSize.height > 0 {
                return browser.frameSize
            }
            return nil
        }

        func setVideoTrack(_ track: RTCVideoTrack?) {
            guard attachedTrack !== track else { return }
            if let old = attachedTrack {
                old.remove(videoView)
                if let frameProxy { old.remove(frameProxy) }
            }
            attachedTrack = track
            hasRenderedWebRTCFrame = false
            videoFrameSize = .zero
            setShowingVideo(false)
            if let track {
                track.add(videoView)
                if let frameProxy { track.add(frameProxy) }
            }
        }

        /// Switch instantaneously to the 60fps H.264 Metal surface during active scrolling or page animation.
        func showMotionVideoIfReady() {
            guard browser.usesWebRTC, hasRenderedWebRTCFrame else { return }
            setShowingVideo(true)
        }

        /// Direct UIKit frame update bypassing SwiftUI body invalidation on every frame.
        /// Displays the razor-sharp 2x Retina WebP still once stationary (and hides H.264 video).
        func displayFrame(_ cgImage: CGImage, tabID: String?) {
            self.tabID = tabID
            imageView.image = UIImage(cgImage: cgImage)
            if fingers.isEmpty || !isShowingVideo {
                setShowingVideo(false)
            }
            settlePredictiveOffsetOnFrame()
        }

        private func handleWebRTCFrameArrival(size: CGSize) {
            if size.width > 0 && size.height > 0 {
                videoFrameSize = size
            }
            if !hasRenderedWebRTCFrame {
                hasRenderedWebRTCFrame = true
                // Only reveal WebRTC immediately if we don't already have a crisp 2x still displayed.
                if imageView.image == nil {
                    setShowingVideo(true)
                }
            }
            if let currentTab = browser.frameTabID ?? browser.page.tabs.first(where: \.active)?.id {
                self.tabID = currentTab
            }
            settlePredictiveOffsetOnFrame()
        }

        private func settlePredictiveOffsetOnFrame() {
            guard predictedOffsetY != 0 else { return }
            // Chrome just delivered a real frame covering the scroll. Clear the
            // predictive shift immediately so the real pixels take over with zero jump.
            predictedOffsetY = 0
            contentContainer.transform = .identity
        }

        private func resetPredictiveOffsetAnimated() {
            isPredictiveScrolling = false
            guard predictedOffsetY != 0 else { return }
            predictedOffsetY = 0
            UIView.animate(withDuration: 0.12, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                self.contentContainer.transform = .identity
            }
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let first = touches.first, let size = activeContentSize else { return }
            if fingers.isEmpty {
                pageRect = RemoteBrowserViewport.contentRect(for: size, in: bounds)
                let point = first.location(in: self)
                guard pageRect.contains(point) else { return }
                edgeStart = point
                dragStartPoint = point
                lastDragY = point.y
                isPredictiveScrolling = false
                if point.x < 16 && browser.page.canGoBack { edge = .left }
                if point.x > bounds.width - 16 && browser.page.canGoForward { edge = .right }
                startedAt = first.timestamp
                lastMove = 0
                lastSentPoints.removeAll(keepingCapacity: true)
            }
            if !fingers.isEmpty && edge != nil { startEdgeTouch() }
            for touch in touches where fingers.count < 5 {
                fingers[touch] = fingers.count
            }
            if fingers.count > 1 {
                edge = nil
                resetPredictiveOffsetAnimated()
                showMotionVideoIfReady()
            }
            if edge == nil { send("touchStart", at: first.timestamp) }
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard !fingers.isEmpty, let touch = touches.first else { return }
            let time = touch.timestamp
            if let edge {
                let p = touch.location(in: self)
                let inward = (p.x - edgeStart.x) * (edge == .left ? 1 : -1)
                let vertical = abs(p.y - edgeStart.y)
                guard hypot(inward, vertical) >= 8, vertical > inward else { return }
                startEdgeTouch()
            }

            // 0ms client-side predictive vertical scroll on single-finger drags.
            if fingers.count == 1, let single = fingers.keys.first {
                let pt = single.location(in: self)
                let totalDX = pt.x - dragStartPoint.x
                let totalDY = pt.y - dragStartPoint.y
                let stepDY = pt.y - lastDragY
                lastDragY = pt.y
                if !isPredictiveScrolling && abs(totalDY) > 5 && abs(totalDY) > abs(totalDX) * 1.35 {
                    isPredictiveScrolling = true
                    showMotionVideoIfReady()
                }
                if isPredictiveScrolling && abs(stepDY) > 0.1 {
                    let raw = predictedOffsetY + stepDY * 0.72
                    // Soft resistance past 48pt, hard cap at 84pt to avoid blank borders.
                    let limit: CGFloat = 84
                    let clamped: CGFloat
                    if abs(raw) <= 48 {
                        clamped = raw
                    } else {
                        let excess = abs(raw) - 48
                        let damped = 48 + min(limit - 48, excess * 0.35)
                        clamped = raw >= 0 ? damped : -damped
                    }
                    predictedOffsetY = clamped
                    contentContainer.transform = CGAffineTransform(translationX: 0, y: clamped)
                }
            }

            // Match Chrome's 60Hz compositor cadence instead of oversampling at 90Hz.
            // Allow for sampling jitter on 60 Hz phones so a slightly early
            // sample doesn't cut a smooth scroll down to 30 Hz.
            guard time - lastMove >= 1.0 / 60 - 0.001 else { return }
            let points = currentPoints(origin: nil)
            if points.count == lastSentPoints.count {
                let moved = zip(points, lastSentPoints).contains {
                    abs($0.x - $1.x) >= 0.0008 || abs($0.y - $1.y) >= 0.0008
                }
                if !moved { return }
            }
            lastMove = time
            send("touchMove", at: time, precomputed: points)
        }

        // Only reserve inward horizontal swipes for history. Deliver the
        // original contact to Chrome before the first vertical movement.
        private func startEdgeTouch() {
            edge = nil
            send("touchStart", at: startedAt, origin: edgeStart)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard !fingers.isEmpty, let touch = touches.first else { return }
            if let edge {
                let point = touch.location(in: self)
                let dx = point.x - edgeStart.x
                if hypot(dx, point.y - edgeStart.y) < 10 {
                    startEdgeTouch()
                    send("touchEnd", at: touch.timestamp)
                } else if abs(dx) > max(55, abs(point.y - edgeStart.y)) {
                    if dx > 0 && edge == .left { browser.goBack() }
                    if dx < 0 && edge == .right { browser.goForward() }
                }
            } else {
                send("touchEnd", at: touch.timestamp)
            }
            fingers.removeAll()
            lastSentPoints.removeAll(keepingCapacity: true)
            edge = nil
            resetPredictiveOffsetAnimated()
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            cancelGesture()
        }

        func cancelGesture() {
            if !fingers.isEmpty && edge == nil {
                send("touchCancel", at: ProcessInfo.processInfo.systemUptime)
            }
            edge = nil
            fingers.removeAll()
            lastSentPoints.removeAll(keepingCapacity: true)
            resetPredictiveOffsetAnimated()
        }

        private func currentPoints(origin: CGPoint?) -> [RemoteBrowserTouch] {
            fingers.map { touch, id in
                let p = origin ?? touch.location(in: self)
                let nx = (((p.x - pageRect.minX) / pageRect.width) * 10_000).rounded() / 10_000
                let ny = (((p.y - pageRect.minY) / pageRect.height) * 10_000).rounded() / 10_000
                return RemoteBrowserTouch(id: id, x: nx, y: ny)
            }.sorted { $0.id < $1.id }
        }

        private func send(_ phase: String, at time: TimeInterval, origin: CGPoint? = nil, precomputed: [RemoteBrowserTouch]? = nil) {
            guard let activeTabID = tabID ?? browser.frameTabID ?? browser.page.tabs.first(where: \.active)?.id else { return }
            let points: [RemoteBrowserTouch]
            if phase == "touchEnd" || phase == "touchCancel" {
                points = []
            } else {
                points = precomputed ?? currentPoints(origin: origin)
                lastSentPoints = points
            }
            let elapsed = (max(0, time - startedAt) * 1_000).rounded() / 1_000
            browser.touch(phase, tab: activeTabID, points: points, elapsed: elapsed)
        }
    }
}

private final class WebRTCFrameProxy: NSObject, RTCVideoRenderer, @unchecked Sendable {
    private let onFrame: @MainActor (CGSize) -> Void

    init(onFrame: @escaping @MainActor (CGSize) -> Void) {
        self.onFrame = onFrame
    }

    func setSize(_ size: CGSize) {}

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        let size = CGSize(width: CGFloat(frame.width), height: CGFloat(frame.height))
        let callback = onFrame
        Task { @MainActor in
            callback(size)
        }
    }
}

/// Chrome owns the selection and the actual input. Keep a private editing
/// buffer for iOS composition and replacements. Only send committed changes.
struct ChromeKeyboard: UIViewRepresentable {
    let browser: RemoteBrowserConnection
    let input: RemoteBrowserFocusedInput

    func makeUIView(context: Context) -> Field {
        Field(browser: browser, input: input)
    }

    func updateUIView(_ field: Field, context: Context) {}

    static func dismantleUIView(_ field: Field, coordinator: ()) {
        field.resignFirstResponder()
        field.text = nil
        field.committed = ""
    }

    final class Field: UITextField, UITextFieldDelegate {
        let browser: RemoteBrowserConnection
        let input: RemoteBrowserFocusedInput
        var committed = ""

        init(browser: RemoteBrowserConnection, input: RemoteBrowserFocusedInput) {
            self.browser = browser
            self.input = input
            super.init(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
            delegate = self
            textColor = .clear
            tintColor = .clear
            let isProseField = input.kind == "text" || input.kind == "textarea"
            let loweredLabel = input.label.lowercased()
            let isOTP = loweredLabel.contains("code") || loweredLabel.contains("otp")
                || loweredLabel.contains("2fa") || loweredLabel.contains("verification")
                || loweredLabel.contains("pin")
            let isUsername = loweredLabel.contains("user") || loweredLabel.contains("login")
                || loweredLabel.contains("account")
            autocorrectionType = (isProseField && !isOTP && !isUsername) ? .default : .no
            autocapitalizationType = (isProseField && !isOTP && !isUsername) ? .sentences : .none
            smartDashesType = .no
            smartQuotesType = .no
            isSecureTextEntry = input.isPassword
            clearsOnBeginEditing = false
            accessibilityIdentifier = input.isPassword ? "browser-live-password" : "browser-live-input"
            accessibilityLabel = input.label.isEmpty ? "Chrome input" : input.label
            switch input.kind {
            case "password": textContentType = .password
            case "email": keyboardType = .emailAddress; textContentType = .emailAddress
            case "url": keyboardType = .URL; textContentType = .URL
            case "number": keyboardType = .decimalPad; if isOTP { textContentType = .oneTimeCode }
            case "tel": keyboardType = .phonePad; textContentType = .telephoneNumber
            case "search": keyboardType = .webSearch; returnKeyType = .search
            default:
                if isOTP {
                    textContentType = .oneTimeCode
                } else if isUsername {
                    textContentType = .username
                }
            }
            addTarget(self, action: #selector(commit), for: .editingChanged)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { becomeFirstResponder() }
        }

        override func deleteBackward() {
            if !hasText && markedTextRange == nil {
                browser.pressKey("BackSpace", focus: input.token)
            } else {
                super.deleteBackward()
            }
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            browser.pressKey("Return", focus: input.token)
            return false
        }

        @objc private func commit() {
            guard markedTextRange == nil, let text, committed != text else { return }
            let common = zip(committed, text).prefix(while: { $0 == $1 }).count
            var deletions = committed.count - common
            while deletions > 0 {
                let batch = min(deletions, 64)
                browser.pressKey("BackSpace", count: batch > 1 ? batch : nil, focus: input.token)
                deletions -= batch
            }
            let added = String(text.dropFirst(common))
            if !added.isEmpty {
                browser.typeText(added, sensitive: input.isPassword, focus: input.token)
            }
            committed = text
        }
    }
}
