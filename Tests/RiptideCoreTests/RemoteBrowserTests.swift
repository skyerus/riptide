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

    @Test func detectsStructuredBrowserToolActivityOnly() {
        let browserTool = ToolActivity(id: "t1", title: "cua_browser · navigate", status: "completed")
        let shellTool = ToolActivity(id: "t2", title: "terminal · git status", status: "completed")
        #expect(RemoteBrowserToolDetector.hasBrowserActivity(in: [browserTool]) == true)
        #expect(RemoteBrowserToolDetector.hasBrowserActivity(in: [shellTool]) == false)
    }
}
