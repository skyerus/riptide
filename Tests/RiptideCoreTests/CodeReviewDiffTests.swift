import Testing
@testable import RiptideCore

@Suite struct CodeReviewDiffTests {
    @Test func splitsFilesAndAnchorsAddedRemovedAndContextLines() throws {
        let diff = CodeReviewDiff("""
        diff --git a/old name.swift b/new name.swift
        similarity index 60%
        rename from old name.swift
        rename to new name.swift
        --- a/old name.swift
        +++ b/new name.swift
        @@ -10,2 +20,2 @@
         context
        --- removed text
        +++ added text
        @@ -42 +54 @@
        -let old = true
        +let new = true
        diff --git a/new.txt b/new.txt
        new file mode 100644
        --- /dev/null
        +++ b/new.txt
        @@ -0,0 +1 @@
        +a new file
        diff --git a/deleted.txt b/deleted.txt
        deleted file mode 100644
        --- a/deleted.txt
        +++ /dev/null
        @@ -1 +0,0 @@
        -a deleted file
        """)
        #expect(diff.files.map(\.path) == ["new name.swift", "new.txt", "deleted.txt"])
        let renamed = try #require(diff.files.first)
        let locations = renamed.lines.compactMap { renamed.location(for: $0) }
        #expect(locations.map(\.label) == [
            "new name.swift (new line 20)", "old name.swift (old line 11)", "new name.swift (new line 21)",
            "old name.swift (old line 42)", "new name.swift (new line 54)",
        ])
        #expect(renamed.additions == 2)
        #expect(renamed.deletions == 2)
        #expect(diff.files[1].oldPath == nil)
        #expect(diff.files[2].newPath == nil)
    }

    @Test func handlesQuotedGitPathsHeaderlessSectionsAndBinaryFiles() {
        let diff = CodeReviewDiff(#"""
        diff --git "a/caf\303\251.swift" "b/caf\303\251.swift"
        --- "a/caf\303\251.swift"
        +++ "b/caf\303\251.swift"
        @@ -1 +1 @@
        -old
        +new
        diff --git a/icons/app logo.png b/icons/app logo.png
        Binary files a/icons/app logo.png and b/icons/app logo.png differ
        --- a/one.txt
        +++ b/one.txt
        @@ -5 +5 @@
        -one
        +two
        --- a/two.txt
        +++ b/two.txt
        @@ -7 +7 @@
        -two
        +three
        """#)
        // A binary file has no ---/+++ markers. Other sections may omit the diff --git marker.
        #expect(diff.files.map(\.path) == ["café.swift", "icons/app logo.png", "one.txt", "two.txt"])
        #expect(diff.files[1].lines.compactMap { diff.files[1].location(for: $0) }.isEmpty)
        #expect(diff.files[3].lines.compactMap { diff.files[3].location(for: $0) }.last?.line == 7)
    }

    @Test func restoresStructuredFileChangesAndAppendsCommentToExistingDraft() throws {
        let patch: JSON = [
            "id": "file-change", "type": "fileChange", "status": "completed",
            "changes": .array([
                ["path": "new.swift", "kind": ["type": "add"], "diff": "+raw first line\n\nraw last line\n"],
                ["path": "old.swift", "kind": ["type": "delete"], "diff": "-raw first line\n"],
                [
                    "path": "src/Old.swift", "kind": ["type": "update", "move_path": "src/New.swift"],
                    "diff": "@@ -9 +18 @@\n-old\n+new\n",
                ],
            ]),
        ]
        let change = try #require(CodexFileChange(patch))
        let files = change.diff.files
        #expect(files[0].lines.compactMap(\.newNumber) == [1, 2, 3])
        #expect(files[1].lines.compactMap(\.oldNumber) == [1])
        let old = try #require(files[2].location(for: files[2].lines[1]))
        let new = try #require(files[2].location(for: files[2].lines[2]))
        let comment = try #require(CodeReviewDiff.Comment(location: new, text: " Keep this check. "))
        #expect(old.label == "src/Old.swift (old line 9)")
        #expect(CodeReviewDiff.Comment(location: old, text: "  \n") == nil)
        #expect(CodeReviewDiff.Comment.append([comment], to: "Please review.") ==
                "Please review.\n\nReview comments\n\n- \"src/New.swift\" (new line 18)\nKeep this check.")
    }

    @Test func rejectsIncompleteChangesAndLeavesUnverifiedLinesUnanchored() throws {
        #expect(CodexFileChange(["id": "one", "type": "fileChange", "status": "declined", "changes": .array([])]) == nil)
        let file = try #require(CodeReviewDiff("--- a/one.txt\n+++ b/one.txt\n-added after an omitted hunk").files.first)
        #expect(file.lines.compactMap { file.location(for: $0) }.isEmpty)
    }
}
