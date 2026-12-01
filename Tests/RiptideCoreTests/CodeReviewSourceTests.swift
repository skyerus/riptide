import Testing
@testable import RiptideCore

@Suite struct CodeReviewSourceTests {
    @Test func resolvesChangedPathsAgainstTheThreadWorktree() {
        let cwd = "/Users/fixture/Worktrees/Release preview"
        #expect(CodeReviewSource.relativePath(for: "Sources/New file.swift", in: cwd) == "Sources/New file.swift")
        #expect(CodeReviewSource.relativePath(for: cwd + "/Sources/New file.swift", in: cwd) == "Sources/New file.swift")
        #expect(CodeReviewSource.relativePath(for: "Sources/café.swift", in: cwd) == "Sources/café.swift")
    }

    @Test func excludesPathsThatCanEscapeTheWorktree() {
        let cwd = "/worktrees/feature"
        let restricted = ["", "/etc/passwd", cwd, "/worktrees/feature-old/README.md",
                          "../outside", "nested/../README.md", cwd + "//config", "./README.md",
                          "C:\\Windows\\file", ".git/config", "submodule/.git", "bad\nfilename"]
        for path in restricted {
            #expect(CodeReviewSource.relativePath(for: path, in: cwd) == nil)
        }
        #expect(CodeReviewSource.relativePath(for: "foo", in: "/") == nil)
        #expect(CodeReviewSource.relativePath(for: "foo", in: "/worktrees/../project") == nil)
    }

    @Test func acceptsOnlyTheLocalThreadWorkingDirectoryWhenEnvironmentsAreExplicit() {
        let cwd = "/worktrees/feature"
        let local: JSON = ["environmentId": "local", "cwd": .string(cwd)]
        let remote: JSON = ["environmentId": "remote", "cwd": .string(cwd)]
        #expect(CodeReviewSource.supportsLocalEnvironment(nil, cwd: cwd))
        #expect(CodeReviewSource.supportsLocalEnvironment(.null, cwd: cwd))
        #expect(CodeReviewSource.supportsLocalEnvironment(.array([local]), cwd: cwd))
        #expect(!CodeReviewSource.supportsLocalEnvironment(.array([]), cwd: cwd))
        #expect(!CodeReviewSource.supportsLocalEnvironment(.array([remote]), cwd: cwd))
        #expect(!CodeReviewSource.supportsLocalEnvironment(.array([local, remote]), cwd: cwd))
        #expect(!CodeReviewSource.supportsLocalEnvironment(.array([local]), cwd: cwd + "/child"))
    }

    @Test func appendsOnlyAQuotedPathAndPreservesTheDraft() {
        let source = CodeReviewSource(path: "Sources/A \"name\".swift", text: "let secret = 1")
        let draft = source.appendingReference(to: "Please check this file.")
        #expect(draft == #"Please check this file."# + "\n\n" + #"File reference: "Sources/A \"name\".swift""#)
        #expect(source.appendingReference(to: draft) == draft)
    }

    @Test func deletedBinaryPatchesHaveNoCurrentSourcePath() throws {
        let diff = CodeReviewDiff("""
        diff --git a/image.png b/image.png
        deleted file mode 100644
        index ecbfb11..0000000
        Binary files a/image.png and /dev/null differ
        """)
        let file = try #require(diff.files.first)
        #expect(file.oldPath == "image.png")
        #expect(file.newPath == nil)
    }
}
