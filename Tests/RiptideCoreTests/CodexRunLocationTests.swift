import Foundation
import Testing
@testable import RiptideCore

struct CodexRunLocationTests {
    private static let object = String(repeating: "b", count: 40)
    private static let requestID = UUID(uuidString: "96E7E660-B38E-47DC-874B-230126E4909A")!
    private static let destination = "/codex/worktrees/riptide-96e7e660-b38e-47dc-874b-230126e4909a"

    @Test func verifiesRootAndBranchBeforeStartingInWorktree() async throws {
        let script = Script()
        let client = CodexLiveClient(transport: script.transport(), workspace: "/studio", projectID: "p")
        #expect(try await client.projectRunRoots() == ["/studio", "/studio/docs"])
        await #expect(throws: CodexLiveError.wrongWorkspace) {
            _ = try await client.worktreeBranches(in: "/unregistered")
        }
        let branches = try await client.worktreeBranches(in: "/studio/docs")
        #expect(branches.map(\.name) == ["origin/main", "release"])
        let branch = try #require(branches.first)
        let checkout = try await client.prepareWorktree(in: "/studio/docs", from: branch, requestID: Self.requestID)
        #expect(checkout.cwd == Self.destination + "/docs")

        let retried = try await client.prepareWorktree(in: "/studio/docs", from: branch, requestID: Self.requestID)
        #expect(retried.cwd == checkout.cwd)
        #expect(await script.addCount == 1)

        let chat = try await client.createSavedChat(at: .worktree(checkout))
        #expect(chat.id == "new")
        #expect(chat.workingDirectory == checkout.cwd)
        #expect(await script.startedPaths == [checkout.cwd])
        await client.close()
    }

    @Test func changesOnlyTheSelectedProjectAndSurfacesHostDenial() async throws {
        let script = Script(denyWrite: true)
        let client = CodexLiveClient(transport: script.transport(), workspace: "/studio", projectID: "p")
        let branch = try #require(try await client.worktreeBranches(in: "/studio").first)
        await #expect(throws: CodexLiveError.rejected("The Codex host’s permissions blocked this Git operation.")) {
            _ = try await client.prepareWorktree(in: "/studio", from: branch, requestID: Self.requestID)
        }
        await #expect(throws: CodexLiveError.wrongWorkspace) {
            _ = try await client.createSavedChat(at: .currentCheckout("/unregistered"))
        }
        #expect(await script.startedPaths.isEmpty)
        let chat = try await client.createSavedChat(at: .currentCheckout("/studio/docs"))
        #expect(chat.id == "new")
        #expect(chat.workingDirectory == "/studio/docs")
        #expect(await script.startedPaths == ["/studio/docs"])
        await client.close()
    }

    @Test func rejectsUntrustedRefsAndFilterKeys() throws {
        #expect(CodexWorktreeBranch("refs/heads/../root", commit: Self.object) == nil)
        #expect(CodexWorktreeBranch("refs/heads/test^{tree}", commit: Self.object) == nil)
        #expect(CodexWorktreeBranch("refs/tags/release", commit: Self.object) == nil)
        #expect(CodexWorktreeBranch("refs/heads/main", commit: "--") == nil)
        #expect(try CodexWorktreeGit.filters("filter.fixture.process\0filter.fixture.clean\0") == ["fixture"])
        #expect(throws: CodexLiveError.invalidResponse) {
            try CodexWorktreeGit.filters("filter.fixture=unsafe.process\0")
        }
        #expect(throws: CodexLiveError.invalidResponse) {
            try CodexWorktreeGit.filters("filter.partial")
        }
    }

    @Test func usesOnlyTheRequestedApprovalPolicyAndChecksTheHostReadback() async throws {
        let script = Script()
        let client = CodexLiveClient(transport: script.transport(), workspace: "/studio", projectID: "p")
        #expect(try await client.initialApprovalPolicies() == [.askAsNeeded, .askBeforeUntrusted])
        _ = try await client.createSavedChat(at: .currentCheckout("/studio"), approvalPolicy: .askBeforeUntrusted)
        _ = try await client.createSavedChat(at: .currentCheckout("/studio"))
        #expect(await script.startPolicies == ["untrusted", nil])
        await client.close()

        let changed = Script(overridePolicy: "on-request")
        let other = CodexLiveClient(transport: changed.transport(), workspace: "/studio", projectID: "p")
        await #expect(throws: CodexLiveError.initialApprovalPolicyMismatch) {
            _ = try await other.createSavedChat(at: .currentCheckout("/studio"), approvalPolicy: .askBeforeUntrusted)
        }
        await other.close()
    }

    private actor Script {
        private let denyWrite: Bool
        private let overridePolicy: String?
        private var registered = false
        private var populated = false
        var addCount = 0
        var startedPaths: [String] = []
        var startPolicies: [String?] = []

        init(denyWrite: Bool = false, overridePolicy: String? = nil) {
            self.denyWrite = denyWrite
            self.overridePolicy = overridePolicy
        }

        nonisolated func transport() -> Transport { Transport(script: self) }

        func response(_ request: JSON) throws -> JSON {
            let params = try #require(request["params"])
            switch request["method"]?.string {
            case "initialize": return ["codexHome": "/codex"]
            case "account/read": return ["account": ["type": "chatgpt"]]
            case "configRequirements/read":
                return ["requirements": ["allowedApprovalPolicies": .array(["on-request", "untrusted"])]]
            case "project/read":
                #expect(params["projectId"] == "p")
                let roots: [JSON] = [["path": "/studio"], ["path": "/studio/docs"]]
                return ["project": ["id": "p", "name": "Studio", "roots": .array(roots)]]
            case "command/exec":
                #expect(params["sandboxPolicy"] == nil && params["permissionProfile"] == nil && params["tty"] == nil)
                #expect(params["env"]?["GIT_DIR"] == .null)
                let commandItems = try #require(params["command"]?.array)
                let args = commandItems.compactMap(\.string)
                #expect(args.first == "git")
                #expect(args.contains("core.hooksPath=/dev/null"))
                #expect(args.contains("protocol.allow=never"))
                let cwd = try #require(params["cwd"]?.string)
                #expect(["/studio", "/studio/docs", destination, destination + "/docs"].contains(cwd))
                if args.contains("--show-prefix") { return command(output: cwd.hasSuffix("/docs") ? "docs/\n" : "\n") }
                if args.contains("for-each-ref") {
                    return command(output:
                        "refs/heads/release\0\0\(object)\nrefs/remotes/origin/HEAD\0refs/remotes/origin/main\0\(object)\n" +
                        "refs/remotes/origin/main\0\0\(object)\n")
                }
                if args.contains("--porcelain") {
                    let row = registered ? "worktree \(destination)\0HEAD \(object)\0detached\0\0" : ""
                    return command(output: "worktree /studio\0HEAD \(object)\0branch refs/heads/release\0\0" + row)
                }
                if args.contains("--end-of-options") {
                    #expect(args.last == "refs/remotes/origin/main^{commit}")
                    return command(output: object + "\n")
                }
                if args.contains("cat-file") {
                    #expect(args.last == object + ":docs")
                    return command(output: "tree\n")
                }
                if args.contains("--no-checkout") {
                    #expect(args.suffix(4) == ["--no-checkout", "--", destination, object])
                    addCount += 1
                    if denyWrite {
                        return command(error: "fatal: could not create .git/worktrees: Operation not permitted", status: 128)
                    }
                    registered = true
                    return command()
                }
                if args.contains("--get-regexp") { return command(output: "filter.fixture.process\0") }
                if args.contains("reset") {
                    #expect(cwd == destination && args.contains("filter.fixture.process="))
                    populated = true
                    return command()
                }
                if args.contains("--quiet") {
                    #expect(populated)
                    return command()
                }
            case "thread/start":
                #expect(params["projectId"] == "p")
                #expect(params["ephemeral"] == .boolean(false))
                let cwd = try #require(params["cwd"]?.string)
                startedPaths.append(cwd)
                let policy = params["approvalPolicy"]?.string
                startPolicies.append(policy)
                return ["thread": ["id": "new", "projectId": "p", "cwd": .string(cwd)],
                        "approvalPolicy": .string(overridePolicy ?? policy ?? "on-request")]
            default: break
            }
            Issue.record("Unexpected request")
            throw CodexLiveError.invalidResponse
        }

        private func command(output: String = "", error: String = "", status: Int = 0) -> JSON {
            ["exitCode": .integer(status), "stdout": .string(output), "stderr": .string(error)]
        }
    }

    private struct Transport: JSONMessageTransport {
        let script: Script
        let incoming: AsyncThrowingStream<Data, any Error>
        private let output: AsyncThrowingStream<Data, any Error>.Continuation

        init(script: Script) {
            self.script = script
            (incoming, output) = AsyncThrowingStream.makeStream()
        }

        func send(_ message: Data) async throws {
            let request = try JSONDecoder().decode(JSON.self, from: message)
            guard let id = request["id"] else { return }
            let result = try await script.response(request)
            output.yield(try JSONEncoder().encode(JSON.reply(id, result: result)))
        }

        func close() async { output.finish() }
    }
}
