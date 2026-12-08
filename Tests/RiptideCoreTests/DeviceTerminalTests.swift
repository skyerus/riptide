import Foundation
import Testing
@testable import RiptideCore

@Suite("Device Terminal Core")
struct DeviceTerminalTests {
    @Test("Ctrl and Meta modifier resolution matches T3 Code behavior")
    func modifierEncoding() {
        #expect(TerminalInputEncoder.resolveModifiedInput(data: "c", modifier: .ctrl, hostPlatform: .linux) == .write("\u{03}"))
        #expect(TerminalInputEncoder.resolveModifiedInput(data: "C", modifier: .ctrl, hostPlatform: .mac) == .write("\u{03}"))
        #expect(TerminalInputEncoder.resolveModifiedInput(data: "v", modifier: .ctrl, hostPlatform: .linux) == .paste)
        #expect(TerminalInputEncoder.resolveModifiedInput(data: "v", modifier: .meta, hostPlatform: .mac) == .paste)
        #expect(TerminalInputEncoder.resolveModifiedInput(data: "v", modifier: .ctrl, hostPlatform: .mac) == .write("\u{16}"))
        #expect(TerminalInputEncoder.resolveModifiedInput(data: "\u{1B}[A", modifier: .ctrl, hostPlatform: .linux) == .write("\u{1B}[1;5A"))
        #expect(TerminalInputEncoder.resolveModifiedInput(data: "\u{1B}[D", modifier: .meta, hostPlatform: .mac) == .write("\u{1B}[1;3D"))
        #expect(TerminalInputEncoder.resolveModifiedInput(data: "b", modifier: .meta, hostPlatform: .linux) == .write("\u{1B}b"))
    }

    @Test("Paste encoding strips unsafe controls and normalizes newlines to CR")
    func pasteEncoding() {
        let raw = "echo hello\r\nls -la\n\u{00}\u{07}\u{7F}ok"
        #expect(TerminalInputEncoder.encodePaste(raw) == "echo hello\rls -la\r   ok")
    }

    @Test("Ghostty theme config generates valid key-value lines")
    func themeConfig() {
        let dark = TerminalThemeSpec.theme(for: .dark).ghosttyThemeConfig()
        #expect(dark.contains("background = #0a0a0a"))
        #expect(dark.contains("palette = 0=#141415"))
        #expect(dark.contains("palette = 15=#fafafa"))
        let light = TerminalThemeSpec.theme(for: .light).ghosttyThemeConfig()
        #expect(light.contains("background = #fcfcfc"))
    }

    @Test("Terminal menu ID allocation and labels match T3 Code")
    func menuLogic() {
        #expect(TerminalMenuLogic.nextTerminalID(existingIDs: []) == "default")
        #expect(TerminalMenuLogic.nextTerminalID(existingIDs: ["default"]) == "terminal-2")
        #expect(TerminalMenuLogic.nextTerminalID(existingIDs: ["default", "terminal-2"]) == "terminal-3")
        #expect(TerminalMenuLogic.displayLabel(for: "default") == "Terminal 1")
        #expect(TerminalMenuLogic.displayLabel(for: "terminal-3") == "Terminal 3")
        #expect(TerminalMenuLogic.statusLabel(status: .running, hasRunningSubprocess: true) == "Running")
        #expect(TerminalMenuLogic.statusLabel(status: .running, hasRunningSubprocess: false) == "Ready")
    }

    @Test("Accessory JSON includes platform modifiers and trailing paste/dismiss buttons")
    func accessoryLayout() throws {
        let json = TerminalAccessoryLayout.itemsJSON(hostPlatform: .linux, pendingModifier: .ctrl, canOperate: true)
        let items = try JSONDecoder().decode([TerminalAccessoryItemSpec].self, from: Data(json.utf8))
        #expect(items.contains { $0.key == "ctrl" && $0.active == true })
        #expect(items.contains { $0.key == "alt" && $0.active == nil })
        #expect(items.contains { $0.key == "paste" && $0.trailing == true })
        #expect(items.contains { $0.key == "dismiss" && $0.trailing == true })
        #expect(TerminalAccessoryLayout.itemsJSON(hostPlatform: .mac, pendingModifier: nil, canOperate: false).isEmpty)
    }

    @Test("FixtureTerminalTransport executes commands and supports multiple sessions")
    func fixtureTransportRoundTrip() async throws {
        let transport = FixtureTerminalTransport(deviceName: "Hermes VPS", workspace: "/srv/workspace")
        var iterator = transport.incoming.makeAsyncIterator()

        let firstData = try await iterator.next()
        let ready = try TerminalWireEvent.decodeJSON(#require(firstData))
        guard case .ready(let workspace, let platform, _, _, _) = ready else {
            Issue.record("Expected ready event, got \(ready)")
            return
        }
        #expect(workspace == "/srv/workspace")
        #expect(platform == .linux)

        try await transport.send(TerminalWireCommand.open(terminalId: "default", cols: 80, rows: 24).encodeJSON())
        let snapEvent = try TerminalWireEvent.decodeJSON(#require(try await iterator.next()))
        guard case .snapshot(let summary, let history) = snapEvent else {
            Issue.record("Expected snapshot event")
            return
        }
        #expect(summary.terminalId == "default")
        #expect(history.contains("Hermes VPS"))

        // Consume sessions update
        _ = try await iterator.next()

        try await transport.send(TerminalWireCommand.write(terminalId: "default", data: "pwd\r").encodeJSON())
        var collected = ""
        for _ in 0..<10 {
            guard let chunk = try await iterator.next() else { break }
            if case .output(_, let text) = try TerminalWireEvent.decodeJSON(chunk) {
                collected += text
                if collected.contains("/srv/workspace") { break }
            }
        }
        #expect(collected.contains("/srv/workspace"))

        await transport.close()
    }
}
