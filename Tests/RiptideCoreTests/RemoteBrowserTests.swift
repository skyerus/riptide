import CoreGraphics
import Foundation
import ImageIO
import NIOCore
import NIOPosix
import RiptideCore
import Testing
import UniformTypeIdentifiers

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

        let openDesktop = RemoteBrowserCommand(
            command: "open",
            mode: "native",
            layout: "desktop",
            viewport: RemoteBrowserViewport(width: 393, height: 740, scale: 3)
        )
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(openDesktop)) as? [String: Any]
        #expect(encoded?["command"] as? String == "open")
        #expect(encoded?["mode"] as? String == "native")
        #expect(encoded?["layout"] as? String == "desktop")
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

    @Test func compositorAppliesScrollCopyRectPatchesAndTabCachePixelAccurately() async throws {
        // Build a 16x24 keyframe with 3 distinct horizontal color bands:
        // rows 0..7   = RED   (255, 0, 0)   -> sticky header
        // rows 8..15  = GREEN (0, 255, 0)   -> scrollable upper content
        // rows 16..23 = BLUE  (0, 0, 255)   -> scrollable lower content
        let keyframeB64 = try makePNGBase64(width: 16, height: 24) { _, y in
            if y < 8 { return (255, 0, 0) }
            if y < 16 { return (0, 255, 0) }
            return (0, 0, 255)
        }
        // New yellow strip (16x8 in 2x canvas space, encoded as 8x4 in 1x src space)
        let yellowPatchB64 = try makePNGBase64(width: 8, height: 4) { _, _ in (255, 255, 0) }
        // Second tab solid cyan keyframe
        let tabBB64 = try makePNGBase64(width: 16, height: 24) { _, _ in (0, 255, 255) }

        let compositor = RemoteBrowserFrameCompositor(maxCachedTabs: 4)
        let decoder = JSONDecoder()

        let kfEvent = try decoder.decode(
            RemoteBrowserEvent.self,
            from: Data(#"{"event":"viewport_frame","tab_id":"tab-a","frame_id":1,"data":"\#(keyframeB64)"}"#.utf8)
        )
        let out1 = try #require(await compositor.apply(kfEvent))
        #expect(out1.size == CGSize(width: 16, height: 24))
        let invalid = try decoder.decode(RemoteBrowserEvent.self, from: Data(
            #"{"event":"viewport_frame","tab_id":"tab-a","scroll_dy":9223372036854775807}"#.utf8
        ))
        #expect(await compositor.apply(invalid) == nil)
        #expect(pixelRGB(out1.image, x: 4, y: 2) == (255, 0, 0))
        #expect(pixelRGB(out1.image, x: 4, y: 10) == (0, 255, 0))
        #expect(pixelRGB(out1.image, x: 4, y: 20) == (0, 0, 255))

        // Scroll down by 4 in 1x src space (8..12 in 1x -> 16..24 in 2x canvas), keeping sticky header [0..4) intact!
        let deltaJSON = """
        {
          "event": "viewport_frame",
          "tab_id": "tab-a",
          "frame_id": 2,
          "src_w": 8,
          "src_h": 12,
          "scroll_dy": 4,
          "scroll_top": 4,
          "scroll_bottom": 12,
          "patches": [{"x": 0, "y": 8, "w": 8, "h": 4, "data": "\(yellowPatchB64)"}]
        }
        """
        let deltaEvent = try decoder.decode(RemoteBrowserEvent.self, from: Data(deltaJSON.utf8))
        let out2 = try #require(await compositor.apply(deltaEvent))
        // Sticky header rows 0..7 must remain RED
        #expect(pixelRGB(out2.image, x: 4, y: 2) == (255, 0, 0))
        // Old BLUE rows 16..23 shifted UP into rows 8..15!
        #expect(pixelRGB(out2.image, x: 4, y: 10) == (0, 0, 255))
        // Newly revealed bottom rows 16..23 painted YELLOW by the scaled 1x patch!
        #expect(pixelRGB(out2.image, x: 4, y: 20) == (255, 255, 0))

        // Switch to tab-b, then switch back to tab-a with cached:true (0 pixel bytes!)
        let tabBEvent = try decoder.decode(
            RemoteBrowserEvent.self,
            from: Data(#"{"event":"viewport_frame","tab_id":"tab-b","frame_id":3,"data":"\#(tabBB64)"}"#.utf8)
        )
        let outB = try #require(await compositor.apply(tabBEvent))
        #expect(pixelRGB(outB.image, x: 4, y: 10) == (0, 255, 255))

        let cachedAEvent = try decoder.decode(
            RemoteBrowserEvent.self,
            from: Data(#"{"event":"viewport_frame","tab_id":"tab-a","frame_id":4,"cached":true}"#.utf8)
        )
        let outCachedA = try #require(await compositor.apply(cachedAEvent))
        #expect(outCachedA.tabID == "tab-a")
        #expect(pixelRGB(outCachedA.image, x: 4, y: 2) == (255, 0, 0))
        #expect(pixelRGB(outCachedA.image, x: 4, y: 10) == (0, 0, 255))
        #expect(pixelRGB(outCachedA.image, x: 4, y: 20) == (255, 255, 0))
    }

    private func makePNGBase64(width: Int, height: Int, pixel: (Int, Int) -> (UInt8, UInt8, UInt8)) throws -> String {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b) = pixel(x, y)
                let i = (y * width + x) * 4
                bytes[i] = r
                bytes[i + 1] = g
                bytes[i + 2] = b
                bytes[i + 3] = 255
            }
        }
        let ctx = try #require(CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try #require(ctx.makeImage())
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        return (data as Data).base64EncodedString()
    }

    private func pixelRGB(_ image: CGImage, x: Int, y: Int) -> (UInt8, UInt8, UInt8) {
        var rgba = [UInt8](repeating: 0, count: 4)
        let ctx = CGContext(
            data: &rgba,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        // Draw full image shifted so top-down (x, y) lands at (0, 0) of the 1x1 context.
        let cgY = -(image.height - 1 - y)
        ctx.draw(image, in: CGRect(x: -x, y: cgY, width: image.width, height: image.height))
        return (rgba[0], rgba[1], rgba[2])
    }

    @Test func decodesStatusAndCookiesEvents() throws {
        let status = try JSONDecoder().decode(
            RemoteBrowserEvent.self,
            from: Data(#"{"event":"status","message":"Starting VPS desktop…"}"#.utf8)
        )
        #expect(status.event == "status")
        #expect(status.message == "Starting VPS desktop…")

        let cookieJSON = """
        {
          "event": "cookies",
          "url": "https://github.com/login",
          "cookies": [
            {"name": "session_id", "value": "abc123", "domain": ".github.com", "path": "/", "secure": true, "http_only": true, "same_site": "Lax"}
          ]
        }
        """
        let cookiesEvent = try JSONDecoder().decode(RemoteBrowserEvent.self, from: Data(cookieJSON.utf8))
        #expect(cookiesEvent.cookies?.count == 1)
        #expect(cookiesEvent.cookies?.first?.name == "session_id")
        #expect(cookiesEvent.cookies?.first?.httpOnly == true)
    }

    @Test func socks5TunnelRelaysTCPTrafficEndToEnd() async throws {
        let group = MultiThreadedEventLoopGroup.singleton
        final class EchoServerHandler: ChannelInboundHandler {
            typealias InboundIn = ByteBuffer
            func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                var buf = unwrapInboundIn(data)
                if let text = buf.readString(length: buf.readableBytes) {
                    let out = context.channel.allocator.buffer(string: "OK:" + text)
                    context.writeAndFlush(NIOAny(out), promise: nil)
                }
            }
        }
        let targetServer = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { ch in
                ch.eventLoop.makeCompletedFuture {
                    try ch.pipeline.syncOperations.addHandler(EchoServerHandler())
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let targetPort = try #require(targetServer.localAddress?.port)

        let tunnel = VPSBrowserTunnel.makeLocalDirect()
        let proxyPort = try await tunnel.start()

        do {
            let received = group.next().makePromise(of: Data.self)
            final class SOCKS5ProbeHandler: ChannelInboundHandler {
                typealias InboundIn = ByteBuffer
                let targetPort: UInt16
                let received: EventLoopPromise<Data>
                var step = 0
                var buf: [UInt8] = []

                init(targetPort: UInt16, received: EventLoopPromise<Data>) {
                    self.targetPort = targetPort
                    self.received = received
                }

                func channelActive(context: ChannelHandlerContext) {
                    var greeting = context.channel.allocator.buffer(capacity: 3)
                    greeting.writeBytes([0x05, 0x01, 0x00])
                    context.writeAndFlush(NIOAny(greeting), promise: nil)
                }

                func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                    var incoming = unwrapInboundIn(data)
                    if let bytes = incoming.readBytes(length: incoming.readableBytes) {
                        buf.append(contentsOf: bytes)
                    }
                    if step == 0, buf.count >= 2 {
                        guard buf[0] == 0x05 && buf[1] == 0x00 else {
                            received.fail(URLError(.badServerResponse))
                            context.close(promise: nil)
                            return
                        }
                        buf.removeFirst(2)
                        step = 1
                        var req = context.channel.allocator.buffer(capacity: 10)
                        req.writeBytes([0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1])
                        req.writeInteger(targetPort, endianness: .big)
                        context.writeAndFlush(NIOAny(req), promise: nil)
                    } else if step == 1, buf.count >= 10 {
                        guard buf[0] == 0x05 && buf[1] == 0x00 else {
                            received.fail(URLError(.cannotConnectToHost))
                            context.close(promise: nil)
                            return
                        }
                        buf.removeFirst(10)
                        step = 2
                        let payload = context.channel.allocator.buffer(string: "hello-socks5")
                        context.writeAndFlush(NIOAny(payload), promise: nil)
                    } else if step == 2, buf.count >= 15 {
                        received.succeed(Data(buf))
                        context.close(promise: nil)
                    }
                }

                func errorCaught(context: ChannelHandlerContext, error: any Error) {
                    received.fail(error)
                    context.close(promise: nil)
                }
            }

            let client = try await ClientBootstrap(group: group)
                .channelInitializer { ch in
                    ch.eventLoop.makeCompletedFuture {
                        try ch.pipeline.syncOperations.addHandler(
                            SOCKS5ProbeHandler(targetPort: UInt16(targetPort), received: received)
                        )
                    }
                }
                .connect(host: "127.0.0.1", port: Int(proxyPort))
                .get()

            let reply = try await received.futureResult.get()
            #expect(String(data: reply, encoding: .utf8) == "OK:hello-socks5")
            try? await client.close().get()
        } catch {
            await tunnel.stop()
            try? await targetServer.close().get()
            throw error
        }
        await tunnel.stop()
        try? await targetServer.close().get()
    }
}
