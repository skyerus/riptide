#if DEBUG
import Foundation
import RiptideCore
import UIKit

/// Local simulator fixture transport that emulates the VPS mobile Chrome protocol with rendered mobile pages.
actor RemoteBrowserFixtureTransport: JSONMessageTransport {
    static func make(initialURL: URL?) -> any JSONMessageTransport {
        #if targetEnvironment(simulator)
        if let endpoint = ProcessInfo.processInfo.environment["RIPTIDE_BROWSER_TEST_SSH"] {
            let fields = endpoint.split(separator: " ").map(String.init)
            if fields.count == 3, let port = UInt16(fields[1]),
               let remote = RemoteProfile(kind: .hermes, name: "Browser test",
                                          address: "ssh://\(fields[0])@127.0.0.1:\(port)", workspace: "/fixture",
                                          mainSessionID: "fixture", sshHostFingerprint: fields[2]),
               let transport = remote.makeHermesScreenTransport(credential: SSHDeviceIdentity().privateCredential) {
                return transport
            }
        }
        #endif
        return RemoteBrowserFixtureTransport(initialURL: initialURL)
    }

    let incoming: AsyncThrowingStream<Data, Error>
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private var pages: [FixturePage]
    private var activeIndex = 0
    private var scrollOffset: CGFloat = 0
    private var emailValue = "skye@sablehouse.co"
    private var passwordValue = ""
    private var focusedField: String?
    private var viewportSize = CGSize(width: 393, height: 740)

    private struct FixturePage {
        var id: String
        var url: String
        var title: String
        var kind: Kind

        enum Kind {
            case githubSignIn
            case supabaseDashboard
            case customSearch(String)
        }
    }

    init(initialURL: URL? = nil) {
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        self.incoming = stream
        self.continuation = continuation
        var initialPages: [FixturePage] = [
            FixturePage(
                id: "tab-github",
                url: initialURL?.absoluteString ?? "https://github.com/login",
                title: "Sign in to GitHub",
                kind: .githubSignIn
            ),
            FixturePage(
                id: "tab-supabase",
                url: "https://supabase.com/dashboard/project/riptide",
                title: "Supabase · riptide-prod",
                kind: .supabaseDashboard
            ),
        ]
        if let initialURL, initialURL.host?.contains("supabase") == true {
            initialPages.swapAt(0, 1)
        }
        self.pages = initialPages
    }

    func send(_ data: Data) async throws {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let command = json["command"] as? String else { return }

        switch command {
        case "open":
            if let vp = json["viewport"] as? [String: Any],
               let w = vp["width"] as? Int, let h = vp["height"] as? Int {
                viewportSize = CGSize(width: max(320, w), height: max(480, h))
            }
            emit([
                "event": "opened",
                "mode": "native",
                "held": true,
                "in_use": true,
                "browser_visible": true,
                "webrtc_supported": false,
                "fallback_supported": true,
                "viewport": ["width": Int(viewportSize.width), "height": Int(viewportSize.height)],
                "page": currentPagePayload(),
            ])
        case "start_fallback_stream":
            emit(["event": "stream_mode", "mode": "mjpeg", "width": Int(viewportSize.width), "height": Int(viewportSize.height)])
            await emitRenderedFrame()
        case "tap":
            let y = (json["y"] as? Double) ?? 0.5
            if case .githubSignIn = pages[activeIndex].kind {
                if y >= 0.34 && y <= 0.45 {
                    focusedField = "email"
                } else if y >= 0.46 && y <= 0.58 {
                    focusedField = "password"
                } else {
                    focusedField = nil
                }
            } else {
                focusedField = nil
            }
            emit(["event": "page_state", "page": currentPagePayload()])
            await emitRenderedFrame()
        case "scroll":
            let dy = CGFloat((json["dy"] as? Double) ?? 0)
            scrollOffset = max(0, min(220, scrollOffset + dy * 0.45))
            await emitRenderedFrame()
        case "type_text":
            if let text = json["text"] as? String {
                if focusedField == "password" || (json["sensitive"] as? Bool) == true {
                    passwordValue += text
                } else {
                    emailValue = text
                }
            }
            await emitRenderedFrame()
        case "navigate":
            if let raw = json["url"] as? String, !raw.isEmpty {
                let kind: FixturePage.Kind
                let title: String
                if raw.contains("github.com") {
                    kind = .githubSignIn
                    title = "Sign in to GitHub"
                } else if raw.contains("supabase.com") {
                    kind = .supabaseDashboard
                    title = "Supabase · riptide-prod"
                } else {
                    kind = .customSearch(raw)
                    title = RemoteBrowserAddressFormatter.displayHost(for: raw) ?? raw
                }
                pages[activeIndex] = FixturePage(id: pages[activeIndex].id, url: raw, title: title, kind: kind)
                scrollOffset = 0
                focusedField = nil
                emit(["event": "page_state", "page": currentPagePayload()])
                await emitRenderedFrame()
            }
        case "switch_tab":
            if let idx = json["index"] as? Int, pages.indices.contains(idx) {
                activeIndex = idx
                scrollOffset = 0
                focusedField = nil
                emit(["event": "page_state", "page": currentPagePayload()])
                await emitRenderedFrame()
            }
        case "new_tab":
            let newPage = FixturePage(
                id: "tab-\(pages.count + 1)",
                url: "https://supabase.com/dashboard/project/riptide",
                title: "New Tab",
                kind: .supabaseDashboard
            )
            pages.append(newPage)
            activeIndex = pages.count - 1
            emit(["event": "page_state", "page": currentPagePayload()])
            await emitRenderedFrame()
        case "close_tab":
            if pages.count > 1 {
                let idx = (json["index"] as? Int) ?? activeIndex
                if pages.indices.contains(idx) {
                    pages.remove(at: idx)
                    activeIndex = min(activeIndex, pages.count - 1)
                    emit(["event": "page_state", "page": currentPagePayload()])
                    await emitRenderedFrame()
                }
            }
        case "back":
            if activeIndex > 0 {
                activeIndex -= 1
                emit(["event": "page_state", "page": currentPagePayload()])
                await emitRenderedFrame()
            }
        case "forward":
            if activeIndex + 1 < pages.count {
                activeIndex += 1
                emit(["event": "page_state", "page": currentPagePayload()])
                await emitRenderedFrame()
            }
        case "reload":
            await emitRenderedFrame()
        case "close":
            emit(["event": "released", "in_use": false, "browser_visible": true])
            continuation.finish()
        default:
            break
        }
    }

    func close() async {
        continuation.finish()
    }

    private func currentPagePayload() -> [String: Any] {
        let active = pages[activeIndex]
        let tabs: [[String: Any]] = pages.enumerated().map { idx, page in
            [
                "id": page.id,
                "index": idx,
                "title": page.title,
                "url": page.url,
                "active": idx == activeIndex,
            ]
        }
        var payload: [String: Any] = [
            "url": active.url,
            "title": active.title,
            "can_go_back": activeIndex > 0,
            "can_go_forward": activeIndex + 1 < pages.count,
            "tabs": tabs,
        ]
        if let focusedField {
            payload["focused_input"] = [
                "kind": focusedField == "password" ? "password" : "email",
                "label": focusedField == "password" ? "GitHub password" : "Username or email",
            ]
        }
        return payload
    }

    private func emit(_ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        continuation.yield(data)
    }

    private func emitRenderedFrame() async {
        let page = pages[activeIndex]
        let size = viewportSize
        let offset = scrollOffset
        let email = emailValue
        let password = passwordValue
        let focused = focusedField
        let imageData = await MainActor.run {
            Self.renderPage(page: page, size: size, scrollOffset: offset, email: email, password: password, focused: focused)
        }
        guard let imageData else { return }
        emit([
            "event": "viewport_frame",
            "data": imageData.base64EncodedString(),
            "width": Int(size.width),
            "height": Int(size.height),
        ])
    }

    @MainActor
    private static func renderPage(
        page: FixturePage,
        size: CGSize,
        scrollOffset: CGFloat,
        email: String,
        password: String,
        focused: String?
    ) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { ctx in
            let rect = CGRect(origin: .zero, size: size)
            let cg = ctx.cgContext

            switch page.kind {
            case .githubSignIn:
                UIColor(red: 0.051, green: 0.067, blue: 0.090, alpha: 1).setFill()
                cg.fill(rect)

                let yOffset = -scrollOffset
                // GitHub Mark circle
                let markRect = CGRect(x: (size.width - 52) / 2, y: 68 + yOffset, width: 52, height: 52)
                UIColor.white.setFill()
                UIBezierPath(ovalIn: markRect).fill()
                UIColor(red: 0.051, green: 0.067, blue: 0.090, alpha: 1).setFill()
                UIBezierPath(ovalIn: markRect.insetBy(dx: 13, dy: 13)).fill()

                let titleStyle = NSMutableParagraphStyle()
                titleStyle.alignment = .center
                let title = NSAttributedString(string: "Sign in to GitHub", attributes: [
                    .font: UIFont.systemFont(ofSize: 24, weight: .semibold),
                    .foregroundColor: UIColor.white,
                    .paragraphStyle: titleStyle,
                ])
                title.draw(in: CGRect(x: 24, y: 140 + yOffset, width: size.width - 48, height: 34))

                // Form card
                let cardRect = CGRect(x: 22, y: 196 + yOffset, width: size.width - 44, height: 286)
                let cardPath = UIBezierPath(roundedRect: cardRect, cornerRadius: 12)
                UIColor(red: 0.086, green: 0.106, blue: 0.133, alpha: 1).setFill()
                cardPath.fill()
                UIColor(red: 0.188, green: 0.212, blue: 0.239, alpha: 1).setStroke()
                cardPath.lineWidth = 1
                cardPath.stroke()

                // Email label + input
                NSAttributedString(string: "Username or email address", attributes: [
                    .font: UIFont.systemFont(ofSize: 13, weight: .medium),
                    .foregroundColor: UIColor(white: 0.85, alpha: 1),
                ]).draw(at: CGPoint(x: 40, y: 218 + yOffset))

                let emailRect = CGRect(x: 40, y: 244 + yOffset, width: size.width - 80, height: 42)
                let emailPath = UIBezierPath(roundedRect: emailRect, cornerRadius: 8)
                UIColor(red: 0.051, green: 0.067, blue: 0.090, alpha: 1).setFill()
                emailPath.fill()
                (focused == "email" ? UIColor.systemBlue : UIColor(red: 0.188, green: 0.212, blue: 0.239, alpha: 1)).setStroke()
                emailPath.lineWidth = focused == "email" ? 2 : 1
                emailPath.stroke()
                NSAttributedString(string: email, attributes: [
                    .font: UIFont.systemFont(ofSize: 15, weight: .regular),
                    .foregroundColor: UIColor.white,
                ]).draw(in: emailRect.insetBy(dx: 12, dy: 11))

                // Password label + input
                NSAttributedString(string: "Password", attributes: [
                    .font: UIFont.systemFont(ofSize: 13, weight: .medium),
                    .foregroundColor: UIColor(white: 0.85, alpha: 1),
                ]).draw(at: CGPoint(x: 40, y: 306 + yOffset))

                let passRect = CGRect(x: 40, y: 332 + yOffset, width: size.width - 80, height: 42)
                let passPath = UIBezierPath(roundedRect: passRect, cornerRadius: 8)
                UIColor(red: 0.051, green: 0.067, blue: 0.090, alpha: 1).setFill()
                passPath.fill()
                (focused == "password" ? UIColor.systemBlue : UIColor(red: 0.188, green: 0.212, blue: 0.239, alpha: 1)).setStroke()
                passPath.lineWidth = focused == "password" ? 2 : 1
                passPath.stroke()
                let dots = password.isEmpty ? "Tap to enter password" : String(repeating: "•", count: password.count)
                NSAttributedString(string: dots, attributes: [
                    .font: UIFont.systemFont(ofSize: 15, weight: .regular),
                    .foregroundColor: password.isEmpty ? UIColor(white: 0.45, alpha: 1) : UIColor.white,
                ]).draw(in: passRect.insetBy(dx: 12, dy: 11))

                // Sign in button
                let btnRect = CGRect(x: 40, y: 400 + yOffset, width: size.width - 80, height: 44)
                let btnPath = UIBezierPath(roundedRect: btnRect, cornerRadius: 8)
                UIColor(red: 0.137, green: 0.525, blue: 0.212, alpha: 1).setFill()
                btnPath.fill()
                NSAttributedString(string: "Sign in", attributes: [
                    .font: UIFont.systemFont(ofSize: 16, weight: .semibold),
                    .foregroundColor: UIColor.white,
                    .paragraphStyle: titleStyle,
                ]).draw(in: btnRect.insetBy(dx: 0, dy: 11))

                // Passkey card below
                let passkeyRect = CGRect(x: 22, y: 504 + yOffset, width: size.width - 44, height: 76)
                let pkPath = UIBezierPath(roundedRect: passkeyRect, cornerRadius: 12)
                UIColor(red: 0.188, green: 0.212, blue: 0.239, alpha: 1).setStroke()
                pkPath.lineWidth = 1
                pkPath.stroke()
                NSAttributedString(string: "Sign in with a passkey", attributes: [
                    .font: UIFont.systemFont(ofSize: 15, weight: .medium),
                    .foregroundColor: UIColor(red: 0.294, green: 0.569, blue: 0.961, alpha: 1),
                    .paragraphStyle: titleStyle,
                ]).draw(in: CGRect(x: 34, y: 522 + yOffset, width: size.width - 68, height: 22))
                NSAttributedString(string: "New to GitHub? Create an account", attributes: [
                    .font: UIFont.systemFont(ofSize: 13, weight: .regular),
                    .foregroundColor: UIColor(white: 0.6, alpha: 1),
                    .paragraphStyle: titleStyle,
                ]).draw(in: CGRect(x: 34, y: 548 + yOffset, width: size.width - 68, height: 20))

            case .supabaseDashboard:
                UIColor(red: 0.071, green: 0.071, blue: 0.078, alpha: 1).setFill()
                cg.fill(rect)
                let yOffset = -scrollOffset
                NSAttributedString(string: "Supabase · riptide-prod", attributes: [
                    .font: UIFont.systemFont(ofSize: 20, weight: .bold),
                    .foregroundColor: UIColor.white,
                ]).draw(at: CGPoint(x: 20, y: 42 + yOffset))
                NSAttributedString(string: "Database healthy · eu-west-2", attributes: [
                    .font: UIFont.systemFont(ofSize: 13, weight: .medium),
                    .foregroundColor: UIColor(red: 0.243, green: 0.812, blue: 0.557, alpha: 1),
                ]).draw(at: CGPoint(x: 20, y: 72 + yOffset))

                for idx in 0..<3 {
                    let card = CGRect(x: 20, y: 112 + CGFloat(idx) * 124 + yOffset, width: size.width - 40, height: 108)
                    let path = UIBezierPath(roundedRect: card, cornerRadius: 12)
                    UIColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1).setFill()
                    path.fill()
                    UIColor(white: 0.22, alpha: 1).setStroke()
                    path.lineWidth = 0.75
                    path.stroke()
                    let labels = [
                        ("Postgres Connections", "18 / 60 active"),
                        ("Edge Functions", "99.98% success (24h)"),
                        ("Auth Sessions", "412 signed-in users"),
                    ]
                    NSAttributedString(string: labels[idx].0, attributes: [
                        .font: UIFont.systemFont(ofSize: 14, weight: .semibold),
                        .foregroundColor: UIColor(white: 0.7, alpha: 1),
                    ]).draw(at: CGPoint(x: 36, y: card.minY + 22))
                    NSAttributedString(string: labels[idx].1, attributes: [
                        .font: UIFont.systemFont(ofSize: 22, weight: .bold),
                        .foregroundColor: UIColor.white,
                    ]).draw(at: CGPoint(x: 36, y: card.minY + 52))
                }

            case .customSearch(let target):
                UIColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1).setFill()
                cg.fill(rect)
                NSAttributedString(string: target, attributes: [
                    .font: UIFont.systemFont(ofSize: 18, weight: .semibold),
                    .foregroundColor: UIColor.white,
                ]).draw(in: CGRect(x: 24, y: 80, width: size.width - 48, height: 60))
            }
        }
        return image.jpegData(compressionQuality: 0.88)
    }
}
#endif
