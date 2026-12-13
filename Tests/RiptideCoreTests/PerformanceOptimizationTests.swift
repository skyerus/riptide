import Foundation
import Testing
@testable import RiptideCore

@Suite("Performance Optimizations")
struct PerformanceOptimizationTests {
    @Test("Mux data frame fast-path slices raw JSON without re-serialization")
    func muxDataFrameFastPath() throws {
        let payloadJSON = #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Hello \"world\" {nested} [1,2,3] \\\\ path"}}}}"#
        let envelope = Data(#"{"mux":"data","ch":"c42","msg":"#.utf8) + Data(payloadJSON.utf8) + Data("}".utf8)
        let extracted = try #require(SSHHostMultiplexer.extractMuxDataFrame(envelope))
        #expect(extracted.channel == "c42")
        #expect(String(decoding: extracted.payload, as: UTF8.self) == payloadJSON)

        // Different key ordering works identically.
        let reordered = Data(#"{"ch":"c7","msg":"#.utf8) + Data(payloadJSON.utf8) + Data(#","mux":"data"}"#.utf8)
        let extractedReordered = try #require(SSHHostMultiplexer.extractMuxDataFrame(reordered))
        #expect(extractedReordered.channel == "c7")
        #expect(String(decoding: extractedReordered.payload, as: UTF8.self) == payloadJSON)

        // Control frames return nil so caller falls back to JSONSerialization.
        let control = Data(#"{"mux":"opened","ch":"c42"}"#.utf8)
        #expect(SSHHostMultiplexer.extractMuxDataFrame(control) == nil)
    }

    @Test("Transcript streaming append scales linearly and tracks latest activity timestamp")
    func transcriptStreamingAppendAndTimestamp() {
        var transcript = Transcript()
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_050)
        transcript.apply(.message(sessionID: "s1", messageID: "u1", role: .user, text: "Write a long response", timestamp: t1))

        let clock = ContinuousClock()
        let start = clock.now
        for i in 0..<2_000 {
            transcript.apply(.message(
                sessionID: "s1",
                messageID: "a1",
                role: .assistant,
                text: "token-\(i) ",
                timestamp: i == 0 ? t2 : nil
            ))
        }
        let elapsed = start.duration(to: clock.now)

        #expect(transcript.entries.count == 2)
        if case .message(.assistant, let body) = transcript.entries[1].content {
            #expect(body.hasPrefix("token-0 token-1 "))
            #expect(body.hasSuffix("token-1999 "))
        } else {
            Issue.record("Expected assistant message entry")
        }
        #expect(elapsed < .seconds(2))
    }

    @Test("WorkspaceSnapshotCache async writes remain sequentially consistent with reads")
    func snapshotCacheAsyncWriteSequentialConsistency() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "riptide-perf-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = WorkspaceSnapshotCache(workspace: "ws-perf", root: root)

        var transcript = Transcript()
        let now = Date(timeIntervalSince1970: 1_700_000_123)
        transcript.apply(.message(sessionID: "s1", messageID: "m1", role: .user, text: "hi", timestamp: now))
        transcript.apply(.message(sessionID: "s1", messageID: "m2", role: .assistant, text: "hello there", timestamp: now.addingTimeInterval(2)))

        cache.saveTranscript(transcript, for: "s1", savedAt: now)
        let restored = try #require(cache.loadTranscript(for: "s1"))
        #expect(restored.entries.count == 2)
        #expect(cache.transcriptModifiedAt(for: "s1") != nil)

        let shell = WorkspaceShellSnapshot(
            sessions: [CachedSessionSummary(id: "s1", title: "Main", cwd: "/tmp", lastActivityAt: now, lastMessagePreview: "hello there")],
            lastModelName: "gpt-5",
            lastConfigOptions: [],
            localSender: "skye",
            updatedAt: now
        )
        cache.saveShell(shell)
        #expect(cache.loadShell() == shell)
    }

    @Test("CodexTranscriptTurn appendReply and appendPlan preserve streaming content")
    func codexTurnAppendInPlace() {
        var turn = CodexTranscriptTurn(id: "t1")
        for i in 0..<500 {
            turn.appendReply("chunk\(i)-", id: "msg-1")
        }
        for i in 0..<200 {
            turn.appendPlan("step\(i)\n", id: "plan-1")
        }
        let reply = turn.entries.first { $0.id == .message("msg-1") }?.message
        #expect(reply?.text.hasPrefix("chunk0-chunk1-") == true)
        #expect(reply?.text.hasSuffix("chunk499-") == true)
        if case .artifact(let plan) = turn.entries.first(where: { $0.id == .artifact(.plan, "plan-1") }) {
            #expect(plan.text.hasPrefix("step0\nstep1\n"))
            #expect(plan.text.hasSuffix("step199\n"))
        } else {
            Issue.record("Expected plan artifact")
        }
    }
}
