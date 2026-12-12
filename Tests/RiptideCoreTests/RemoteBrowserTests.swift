import CoreGraphics
import Foundation
import RiptideCore
import Testing

struct RemoteBrowserTests {
    @Test func parsesBrowserActionCardWithURLAndDefaultAction() {
        let source = """
        {
          "card_id": "browser_github_login",
          "kind": "browser",
          "title": "Sign in to GitHub",
          "subtitle": "Complete 2FA to continue",
          "url": "https://www.github.com/login"
        }
        """
        let card = ActionCard(jsonSource: source)
        #expect(card != nil)
        #expect(card?.kind == .browser)
        #expect(card?.browserURL?.absoluteString == "https://www.github.com/login")
        #expect(card?.browserDisplayHost == "github.com")
        #expect(card?.actions.count == 1)
        #expect(card?.actions.first?.id == "open_browser")
        #expect(card?.actions.first?.label == "Open Browser")
    }

    @Test func rejectsUnsafeBrowserActionCardURL() {
        let source = """
        {
          "kind": "browser",
          "title": "Bad link",
          "url": "javascript:alert(1)"
        }
        """
        #expect(ActionCard(jsonSource: source) == nil)
    }

    @Test func normalizesOmniboxURLsDomainsAndSearchQueries() {
        #expect(RemoteBrowserAddressFormatter.normalizedInput("https://stripe.com/dashboard") == "https://stripe.com/dashboard")
        #expect(RemoteBrowserAddressFormatter.normalizedInput("github.com/pulls") == "https://github.com/pulls")
        #expect(RemoteBrowserAddressFormatter.normalizedInput("localhost:3000") == "http://localhost:3000")
        #expect(RemoteBrowserAddressFormatter.normalizedInput("swift webrtc metal") == "https://www.google.com/search?q=swift%20webrtc%20metal")
        #expect(RemoteBrowserAddressFormatter.normalizedInput("   ") == nil)
        #expect(RemoteBrowserAddressFormatter.displayHost(for: "https://www.accounts.google.com/signin") == "accounts.google.com")
    }

    @Test func decodesNativeRemoteBrowserEvents() throws {
        let raw = """
        {
          "event": "opened",
          "mode": "native",
          "held": true,
          "in_use": true,
          "browser_visible": true,
          "webrtc_supported": true,
          "viewport": { "width": 520, "height": 980 },
          "page": {
            "url": "https://github.com/login",
            "title": "Sign in to GitHub",
            "can_go_back": true,
            "can_go_forward": false,
            "tabs": [
              { "id": "t1", "index": 0, "title": "Sign in to GitHub", "url": "https://github.com/login", "active": true }
            ],
            "focused_input": { "kind": "password", "label": "Password" }
          }
        }
        """
        let event = try JSONDecoder().decode(RemoteBrowserEvent.self, from: Data(raw.utf8))
        #expect(event.event == "opened")
        #expect(event.webrtcSupported == true)
        #expect(event.page?.displayHost == "github.com")
        #expect(event.page?.isSecure == true)
        #expect(event.page?.tabs.count == 1)
        #expect(event.page?.focusedInput?.isPassword == true)
    }

    @Test func touchesUseTheDisplayedPageAfterRotationOrKeyboardResize() {
        let page = CGSize(width: 780, height: 1400)
        let short = RemoteBrowserViewport.contentRect(for: page, in: CGRect(x: 0, y: 0, width: 390, height: 350))
        #expect(short == CGRect(x: 97.5, y: 0, width: 195, height: 350))
        #expect(!short.contains(CGPoint(x: 30, y: 150)))
        let wide = RemoteBrowserViewport.contentRect(for: CGSize(width: 800, height: 400),
                                                     in: CGRect(x: 0, y: 0, width: 400, height: 700))
        #expect(wide == CGRect(x: 0, y: 250, width: 400, height: 200))
    }

    @Test func negotiatedTouchFramesKeepTabAndFieldIdentity() throws {
        let initial = Data(#"{"event":"opened","mode":"touch_v1","held":true,"page":{"focused_input":{"kind":"email","label":"Email","token":"field-1"}}}"#.utf8)
        let event = try JSONDecoder().decode(RemoteBrowserEvent.self, from: initial)
        #expect(event.page?.focusedInput?.token == "field-1")
        let frame = try JSONDecoder().decode(RemoteBrowserEvent.self, from: Data(#"{"event":"viewport_frame","tab_id":"tab-b","frame_id":7}"#.utf8))
        #expect(frame.frameID == 7)
        #expect(frame.tabID == "tab-b")
        let command = RemoteBrowserCommand(command: "touch", tabID: frame.tabID, phase: "touchMove",
                                           points: [.init(id: 0, x: -0.1, y: 0.65), .init(id: 1, x: 1.2, y: 0.4)],
                                           elapsed: 0.03)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(command)) as? [String: Any]
        #expect(json?["tab_id"] as? String == "tab-b")
        #expect(json?["phase"] as? String == "touchMove")
        #expect(json?["elapsed"] as? Double == 0.03)
        let points = try #require(json?["points"] as? [[String: Double]])
        #expect(points.map { $0["x"] } == [0, 1])
        #expect(points.map { $0["y"] } == [0.65, 0.4])
    }

    @Test func detectsStructuredBrowserToolActivityOnly() {
        let browserTool = ToolActivity(id: "t1", title: "cua_browser · navigate", status: "completed")
        let shellTool = ToolActivity(id: "t2", title: "terminal · git status", status: "completed")
        #expect(RemoteBrowserToolDetector.hasBrowserActivity(in: [browserTool]) == true)
        #expect(RemoteBrowserToolDetector.hasBrowserActivity(in: [shellTool]) == false)
    }
}
