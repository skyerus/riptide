import CoreGraphics
import RiptideCore
import SwiftUI
import UIKit

/// Touch coordinates belong to the displayed page, including while Chrome
/// resizes for the software keyboard or the phone changes orientation.
struct BrowserTouchSurface: UIViewRepresentable {
    let browser: RemoteBrowserConnection

    func makeUIView(context: Context) -> TouchView {
        let view = TouchView(browser: browser)
        browser.attachTouchSurface(view)
        return view
    }

    func updateUIView(_ view: TouchView, context: Context) {
        browser.attachTouchSurface(view)
        view.isUserInteractionEnabled = browser.isInteractive
    }

    static func dismantleUIView(_ view: TouchView, coordinator: ()) {
        view.cancelGesture()
        view.browser.detachTouchSurface(view)
    }

    final class TouchView: UIImageView {
        let browser: RemoteBrowserConnection
        var tabID: String? {
            willSet { if newValue != tabID { cancelGesture() } }
        }
        private var fingers: [UITouch: Int] = [:]
        private var startedAt: TimeInterval = 0
        private var lastMove: TimeInterval = 0
        private var lastSentPoints: [RemoteBrowserTouch] = []
        private var pageRect = CGRect.zero
        private var edge: UIRectEdge?
        private var edgeStart = CGPoint.zero

        init(browser: RemoteBrowserConnection) {
            self.browser = browser
            super.init(frame: .zero)
            backgroundColor = .systemBackground
            contentMode = .scaleAspectFit
            isMultipleTouchEnabled = true
            isUserInteractionEnabled = true
            accessibilityIdentifier = "remote-browser-surface"
            isAccessibilityElement = true
            accessibilityLabel = "Chrome page"
            accessibilityTraits = [.allowsDirectInteraction]
            setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override var intrinsicContentSize: CGSize {
            CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric)
        }

        /// Direct UIKit frame update bypassing SwiftUI body invalidation on every frame.
        func displayFrame(_ cgImage: CGImage, tabID: String?) {
            self.tabID = tabID
            self.image = UIImage(cgImage: cgImage)
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let first = touches.first, let size = image?.size, size.width > 0, size.height > 0 else { return }
            if fingers.isEmpty {
                pageRect = RemoteBrowserViewport.contentRect(for: size, in: bounds)
                let point = first.location(in: self)
                guard pageRect.contains(point) else { return }
                edgeStart = point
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
            if fingers.count > 1 { edge = nil }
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
                // Emit final finger position if it moved since the last throttled touchMove
                // so inertial flick velocity is never truncated on release.
                let finalPoints = currentPoints(origin: nil)
                let moved = finalPoints.count != lastSentPoints.count || zip(finalPoints, lastSentPoints).contains {
                    abs($0.x - $1.x) >= 0.0008 || abs($0.y - $1.y) >= 0.0008
                }
                if moved {
                    send("touchMove", at: touch.timestamp, precomputed: finalPoints)
                }
                send("touchEnd", at: touch.timestamp)
            }
            fingers.removeAll()
            lastSentPoints.removeAll(keepingCapacity: true)
            edge = nil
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
