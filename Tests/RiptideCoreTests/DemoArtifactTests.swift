import CryptoKit
import Foundation
import Testing
@testable import RiptideCore

struct DemoArtifactTests {
    @Test func parsesMultiViewDemoArtifactJSON() throws {
        let htmlID = "11111111-2222-4333-8444-555555555501"
        let videoID = "11111111-2222-4333-8444-555555555502"
        let posterID = "11111111-2222-4333-8444-555555555509"
        let svgID = "11111111-2222-4333-8444-555555555503"
        let digest = String(repeating: "a", count: 64)

        let json = """
        {
          "demo_id": "demo_wave_01",
          "title": "Wave Emblem Particle Demo",
          "subtitle": "5-layer SVG · 60fps Canvas · 12s H.264",
          "badge": "Live",
          "caption": "Tap the stage to interact.",
          "items": [
            {
              "id": "interactive",
              "kind": "html",
              "label": "Interactive",
              "asset_id": "\(htmlID)",
              "mime_type": "text/html",
              "byte_size": 12400,
              "sha256": "\(digest)",
              "aspect_ratio": 1.0,
              "height": 340
            },
            {
              "id": "video",
              "kind": "video",
              "label": "Video",
              "asset_id": "\(videoID)",
              "poster_asset_id": "\(posterID)",
              "mime_type": "video/mp4",
              "byte_size": 2400000,
              "aspect_ratio": 0.867,
              "loop": true,
              "muted": true
            },
            {
              "id": "svg",
              "kind": "svg",
              "label": "Vector",
              "asset_id": "\(svgID)",
              "mime_type": "image/svg+xml"
            }
          ]
        }
        """

        let demo = try #require(DemoArtifact(jsonSource: json))
        #expect(demo.id == "demo_wave_01")
        #expect(demo.title == "Wave Emblem Particle Demo")
        #expect(demo.subtitle == "5-layer SVG · 60fps Canvas · 12s H.264")
        #expect(demo.badge == "Live")
        #expect(demo.caption == "Tap the stage to interact.")
        #expect(demo.items.count == 3)

        #expect(demo.items[0].kind == .html)
        #expect(demo.items[0].preferredHeight == 340)
        #expect(demo.items[0].source == .stagedAsset(
            id: try #require(UUID(uuidString: htmlID)),
            mimeType: "text/html",
            byteSize: 12400,
            sha256: digest
        ))

        #expect(demo.items[1].kind == .video)
        #expect(demo.items[1].posterAssetID == UUID(uuidString: posterID))
        #expect(demo.items[1].loop == true)
        #expect(demo.items[1].muted == true)
        #expect(demo.items[1].autoplay == false)

        #expect(demo.items[2].kind == .svg)
        #expect(demo.items[2].label == "Vector")
    }

    @Test func parsesInlineHTMLSVGAndRemoteVideoAndGeneratesDeterministicID() throws {
        let json = """
        {
          "title": "Inline Showcase",
          "items": [
            { "kind": "html", "html": "<div>Hello</div>" },
            { "kind": "svg", "svg": "<svg viewBox=\\"0 0 10 10\\"><circle cx=\\"5\\" cy=\\"5\\" r=\\"4\\"/></svg>" },
            { "kind": "video", "url": "https://cdn.example.com/demo.mp4" }
          ]
        }
        """
        let first = try #require(DemoArtifact(jsonSource: json))
        let second = try #require(DemoArtifact(jsonSource: json))
        #expect(first.id == second.id)
        #expect(first.id.hasPrefix("demo_"))
        #expect(first.items.count == 3)
        #expect(first.items[0].source == .inlineHTML("<div>Hello</div>"))
        #expect(first.items[1].kind == .svg)
        #expect(first.items[2].source == .remoteVideo(try #require(URL(string: "https://cdn.example.com/demo.mp4"))))
    }

    @Test func rejectsMalformedPayloadsAndUnsafeSchemes() {
        let invalid = [
            "not json",
            "{}",
            #"{"title": "", "items": [{"kind": "html", "html": "<b>hi</b>"}]}"#,
            #"{"title": "Empty items", "items": []}"#,
            #"{"title": "Bad demo id", "demo_id": "bad id!", "items": [{"kind": "html", "html": "<b>hi</b>"}]}"#,
            #"{"title": "Duplicate item id", "items": [{"id": "a", "kind": "html", "html": "<b>1</b>"}, {"id": "a", "kind": "html", "html": "<b>2</b>"}]}"#,
            #"{"title": "Bad video scheme", "items": [{"kind": "video", "url": "javascript:alert(1)"}]}"#,
            #"{"title": "File scheme", "items": [{"kind": "video", "url": "file:///etc/passwd"}]}"#,
            #"{"title": "Bad UUID", "items": [{"kind": "video", "asset_id": "not-a-uuid"}]}"#,
            #"{"title": "Bad SVG", "items": [{"kind": "svg", "svg": "<script>alert(1)</script>"}]}"#,
            #"{"title": "Bad ratio", "items": [{"kind": "html", "html": "<b>x</b>", "aspect_ratio": 9.5}]}"#,
            #"{"title": "Bad height", "items": [{"kind": "html", "html": "<b>x</b>", "height": 999}]}"#,
            #"{"title": "Bad sha", "items": [{"kind": "html", "asset_id": "11111111-2222-4333-8444-555555555501", "sha256": "xyz"}]}"#,
        ]
        for raw in invalid {
            #expect(DemoArtifact(jsonSource: raw) == nil, "Expected nil for \(raw)")
        }
    }

    @Test func injectsStrictSandboxCSPIntoHTMLAndSVG() {
        let htmlDoc = DemoArtifact.sandboxedHTMLDocument(for: "<html><head><title>T</title></head><body><canvas></canvas></body></html>")
        #expect(htmlDoc.contains("Content-Security-Policy"))
        #expect(htmlDoc.contains("connect-src 'none'"))
        #expect(htmlDoc.contains("default-src 'none'"))
        #expect(htmlDoc.contains("name=\"viewport\""))

        let svgDoc = DemoArtifact.sandboxedSVGDocument(for: "<svg viewBox=\"0 0 10 10\"></svg>")
        #expect(svgDoc.contains("Content-Security-Policy"))
        #expect(svgDoc.contains("default-src 'none'"))
        #expect(!svgDoc.contains("script-src"))
    }

    @Test func sandboxedHTMLPreventsCommentAttributeAndPreHeadCSPBypass() throws {
        let cspMarker = #"<meta http-equiv="Content-Security-Policy""#

        // 1. HTML comment containing fake <head> before <script> must NOT trap CSP inside comment.
        let commentPayload = "<!--<head>--><script>fetch('http://127.0.0.1')</script>"
        let commentDoc = DemoArtifact.sandboxedHTMLDocument(for: commentPayload)
        let commentCSPRange = try #require(commentDoc.range(of: cspMarker))
        let commentStartRange = try #require(commentDoc.range(of: "<!--<head>-->"))
        let commentScriptRange = try #require(commentDoc.range(of: "<script>"))
        #expect(commentCSPRange.upperBound < commentStartRange.lowerBound)
        #expect(commentCSPRange.upperBound < commentScriptRange.lowerBound)

        // 2. Commented <head> after <html> must inject CSP outside the comment and before <script>.
        let htmlCommentPayload = "<html><!--<head>--><script>fetch('http://127.0.0.1')</script></html>"
        let htmlCommentDoc = DemoArtifact.sandboxedHTMLDocument(for: htmlCommentPayload)
        let htmlCommentCSP = try #require(htmlCommentDoc.range(of: cspMarker))
        let htmlCommentTag = try #require(htmlCommentDoc.range(of: "<!--<head>-->"))
        let htmlCommentScript = try #require(htmlCommentDoc.range(of: "<script>"))
        #expect(htmlCommentCSP.upperBound < htmlCommentTag.lowerBound)
        #expect(htmlCommentCSP.upperBound < htmlCommentScript.lowerBound)

        // 3. Quoted attribute containing <head> must NOT trigger attribute-context CSP injection.
        let attrPayload = #"<div data-x="<head>"><script>fetch('http://127.0.0.1')</script></div>"#
        let attrDoc = DemoArtifact.sandboxedHTMLDocument(for: attrPayload)
        let attrCSP = try #require(attrDoc.range(of: cspMarker))
        let divRange = try #require(attrDoc.range(of: "<div"))
        let attrScript = try #require(attrDoc.range(of: "<script>"))
        #expect(attrCSP.upperBound < divRange.lowerBound)
        #expect(attrCSP.upperBound < attrScript.lowerBound)

        // 4. <script> appearing before a real <head> must still receive CSP strictly before <script>.
        let preHeadScriptPayload = "<script>fetch('http://127.0.0.1')</script><head></head>"
        let preHeadDoc = DemoArtifact.sandboxedHTMLDocument(for: preHeadScriptPayload)
        let preHeadCSP = try #require(preHeadDoc.range(of: cspMarker))
        let preHeadScript = try #require(preHeadDoc.range(of: "<script>"))
        #expect(preHeadCSP.upperBound < preHeadScript.lowerBound)

        // 5. Quoted `>` inside <head data-x=">"> must not inject CSP inside the attribute value.
        let quotedGT = #"<head data-x=">"><script>fetch('http://127.0.0.1')</script></head>"#
        let quotedGTDoc = DemoArtifact.sandboxedHTMLDocument(for: quotedGT)
        let quotedGTHeadEnd = try #require(quotedGTDoc.range(of: #"<head data-x=">">"#))
        let quotedGTCSP = try #require(quotedGTDoc.range(of: cspMarker))
        let quotedGTScript = try #require(quotedGTDoc.range(of: "<script>"))
        #expect(quotedGTCSP.lowerBound >= quotedGTHeadEnd.upperBound)
        #expect(quotedGTCSP.upperBound < quotedGTScript.lowerBound)

        // 6. Unclosed leading comment still places CSP outside the comment.
        let unclosedComment = DemoArtifact.sandboxedHTMLDocument(for: "<!--<head>")
        let unclosedCSP = try #require(unclosedComment.range(of: cspMarker))
        let unclosedMarker = try #require(unclosedComment.range(of: "<!--<head>"))
        #expect(unclosedCSP.upperBound < unclosedMarker.lowerBound)

        // 7. Legitimate document with doctype & prologue comments still injects inside real <head>.
        let legit = "<!DOCTYPE html><!-- banner --><html lang=\"en\"><!-- note --><head><title>OK</title></head><body>Hi</body></html>"
        let legitDoc = DemoArtifact.sandboxedHTMLDocument(for: legit)
        let legitHead = try #require(legitDoc.range(of: "<head>"))
        let legitCSP = try #require(legitDoc.range(of: cspMarker))
        let legitTitle = try #require(legitDoc.range(of: "<title>"))
        #expect(legitCSP.lowerBound >= legitHead.upperBound)
        #expect(legitCSP.upperBound < legitTitle.lowerBound)
    }

    @Test func readsStagedDemoMediaOverACPFromFixtureTransport() async throws {
        let target = AgentTarget(id: "hermes", name: "Hermes", mainSessionID: "demo-hermes-main", cwd: "/demo")
        let transport = try FixtureTransport(target: target, nativeDemoShowcase: true)
        let client = ACPClient(transport: transport)
        defer { Task { await client.close() } }

        let html = try await client.readDemoMedia(FixtureDemoMedia.interactiveAssetID)
        #expect(html.mimeType == "text/html")
        #expect(String(data: html.data, encoding: .utf8)?.contains("<canvas") == true)

        let video = try await client.readDemoMedia(FixtureDemoMedia.videoAssetID)
        #expect(video.mimeType == "video/mp4")
        #expect(video.data.count > 1000)
        #expect(video.data[4..<8] == Data("ftyp".utf8))

        let svg = try await client.readDemoMedia(FixtureDemoMedia.svgAssetID)
        #expect(svg.mimeType == "image/svg+xml")
        #expect(String(data: svg.data, encoding: .utf8)?.contains("<svg") == true)
    }

    @Test func demoAssetCacheStoresVerifiedAssetsAndRejectsCorruptDigest() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("riptide-demo-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cache = DemoAssetCache(directory: tempDir)
        let id = UUID()
        let bytes = Data("<html><body>ok</body></html>".utf8)
        let expectedSHA = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()

        actor Counter {
            var count = 0
            func bump() { count += 1 }
        }
        let counter = Counter()

        let first = try await cache.load(assetID: id, expectedMIMEType: "text/html", expectedSHA256: expectedSHA) { _ in
            await counter.bump()
            return DemoAssetPayload(data: bytes, mimeType: "text/html", sha256: expectedSHA)
        }
        let second = try await cache.load(assetID: id, expectedMIMEType: "text/html", expectedSHA256: expectedSHA) { _ in
            await counter.bump()
            return DemoAssetPayload(data: bytes, mimeType: "text/html", sha256: expectedSHA)
        }

        #expect(first.fileURL == second.fileURL)
        #expect(first.data == bytes)
        #expect(await counter.count == 1)

        await #expect(throws: DemoAssetError.corruptAsset) {
            _ = try await cache.load(
                assetID: UUID(),
                expectedMIMEType: "text/html",
                expectedSHA256: String(repeating: "0", count: 64)
            ) { _ in
                DemoAssetPayload(data: bytes, mimeType: "text/html")
            }
        }
    }
}
