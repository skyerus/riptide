import RiptideCore
import SwiftUI
import UIKit

/// Touch coordinates belong to the displayed page, including while Chrome
/// resizes for the software keyboard or the phone changes orientation.
struct BrowserTouchSurface: UIViewRepresentable {
    let browser: RemoteBrowserConnection

    func makeUIView(context: Context) -> TouchView {
        TouchView(browser: browser)
    }

    func updateUIView(_ view: TouchView, context: Context) {
        view.image = browser.fallbackImage
        view.tabID = browser.frameTabID
        view.isUserInteractionEnabled = browser.isInteractive
    }

    static func dismantleUIView(_ view: TouchView, coordinator: ()) {
        view.cancelGesture()
    }

    final class TouchView: UIImageView {
        let browser: RemoteBrowserConnection
        var tabID: String? {
            willSet { if newValue != tabID { cancelGesture() } }
        }
        private var fingers: [UITouch: Int] = [:]
        private var startedAt: TimeInterval = 0
        private var lastMove: TimeInterval = 0
        private var pageRect = CGRect.zero
        private var edge: UIRectEdge?
        private var edgeStart = CGPoint.zero

        init(browser: RemoteBrowserConnection) {
            self.browser = browser
            super.init(frame: .zero)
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
            guard time - lastMove >= 1.0 / 90 else { return }
            lastMove = time
            send("touchMove", at: time)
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
        }

        private func send(_ phase: String, at time: TimeInterval, origin: CGPoint? = nil) {
            guard let tabID else { return }
            let points: [RemoteBrowserTouch] = phase == "touchEnd" || phase == "touchCancel" ? [] :
                fingers.map { touch, id in
                    let p = origin ?? touch.location(in: self)
                    return RemoteBrowserTouch(id: id, x: (p.x - pageRect.minX) / pageRect.width,
                                              y: (p.y - pageRect.minY) / pageRect.height)
                }.sorted { $0.id < $1.id }
            browser.touch(phase, tab: tabID, points: points, elapsed: max(0, time - startedAt))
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
            super.init(frame: .zero)
            delegate = self
            textColor = .clear
            tintColor = .clear
            autocorrectionType = .no
            autocapitalizationType = .none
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
            case "number": keyboardType = .decimalPad
            case "tel": keyboardType = .phonePad
            case "search": keyboardType = .webSearch; returnKeyType = .search
            default: break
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
            for _ in committed.dropFirst(common) {
                browser.pressKey("BackSpace", focus: input.token)
            }
            browser.typeText(String(text.dropFirst(common)), sensitive: input.isPassword, focus: input.token)
            committed = text
        }
    }
}
