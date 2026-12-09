import Foundation
import Testing
@testable import RiptideCore

struct AssistantCitationTests {
    @Test
    func roundTripsHrefAndMarkdownSerializationWithSpecialCharactersAndComment() throws {
        let citation = try #require(AssistantCitation(
            environmentId: "env/local..1",
            threadId: "thread!*'()_1",
            messageId: "msg:abc?x=1&y=2",
            text: "First line\n\nSecond line with emoji 🚀 & <tags>",
            comment: "Check this edge case?",
            start: 12,
            end: 58,
            prefix: "before context ",
            suffix: " after context"
        ))

        let href = AssistantCitation.formatHref(citation)
        #expect(href.hasPrefix("t3-citation://v1/"))
        let parsed = try #require(AssistantCitation.parseHref(href))
        #expect(parsed == citation)

        let markdown = AssistantCitation.serialize(citation)
        #expect(markdown == "[Assistant quote](\(href))")
        let matches = AssistantCitation.collect(in: "Look at \(markdown) please.")
        #expect(matches.count == 1)
        #expect(matches[0].citation == citation)
        #expect(matches[0].source == markdown)
    }

    @Test
    func parsesT3CodeURLSearchParamsPlusEncodedSpaces() throws {
        let t3Href = "t3-citation://v1/env-1/thread-1/msg-1?text=Hello+world&start=6&end=17&prefix=Intro+&suffix=+tail&comment=Fix+this"
        let parsed = try #require(AssistantCitation.parseHref(t3Href))
        #expect(parsed.environmentId == "env-1")
        #expect(parsed.threadId == "thread-1")
        #expect(parsed.messageId == "msg-1")
        #expect(parsed.text == "Hello world")
        #expect(parsed.start == 6)
        #expect(parsed.end == 17)
        #expect(parsed.prefix == "Intro ")
        #expect(parsed.suffix == " tail")
        #expect(parsed.comment == "Fix this")
    }

    @Test
    func rejectsMalformedOrOutOfBoundsHrefs() {
        #expect(AssistantCitation.parseHref("https://v1/a/b/c?text=hi&start=0&end=2&prefix=&suffix=") == nil)
        #expect(AssistantCitation.parseHref("t3-citation://v2/a/b/c?text=hi&start=0&end=2&prefix=&suffix=") == nil)
        #expect(AssistantCitation.parseHref("t3-citation://v1/a/b?text=hi&start=0&end=2&prefix=&suffix=") == nil)
        #expect(AssistantCitation.parseHref("t3-citation://v1/a/b/c?text=%20%20&start=0&end=2&prefix=&suffix=") == nil)
        #expect(AssistantCitation.parseHref("t3-citation://v1/a/b/c?text=hi&start=2&end=2&prefix=&suffix=") == nil)
        #expect(AssistantCitation.parseHref("t3-citation://v1/a/b/c?text=hi&start=0&end=2&prefix=&suffix=&extra=1") == nil)
        #expect(AssistantCitation.parseHref("t3-citation://v1/a/b/c?text=hi&start=0&end=2&prefix=&suffix=#frag") == nil)
    }

    @Test
    func labelPrefersCommentAndAvoidsSplittingEmojiSurrogatePairs() throws {
        let base = try #require(AssistantCitation(
            environmentId: "env",
            threadId: "thread",
            messageId: "msg",
            text: "Quoted passage text",
            start: 0,
            end: 19,
            prefix: "",
            suffix: ""
        ))
        #expect(base.label == "Quoted passage text")
        #expect(base.withComment("  Explain why this happens  ").label == "Explain why this happens")
        #expect(base.withComment("   ").comment == nil)

        // 63 ASCII chars + 1 emoji (2 UTF-16 code units) => must not split the surrogate pair at 64.
        let emojiText = String(repeating: "a", count: 63) + "🚀tail"
        let emojiCitation = try #require(AssistantCitation(
            environmentId: "env",
            threadId: "thread",
            messageId: "msg",
            text: emojiText,
            start: 0,
            end: emojiText.utf16.count,
            prefix: "",
            suffix: ""
        ))
        #expect(emojiCitation.label == String(repeating: "a", count: 63) + "…")
    }

    @Test
    func expandsForProviderAndRoundTripsLosslesslyBackToDraft() throws {
        let first = try #require(AssistantCitation(
            environmentId: "hermes",
            threadId: "demo-hermes-main",
            messageId: "welcome",
            text: "Use <script> & > carefully",
            start: 0,
            end: 26,
            prefix: "",
            suffix: ""
        ))
        let second = try #require(AssistantCitation(
            environmentId: "hermes",
            threadId: "demo-hermes-main",
            messageId: "welcome",
            text: "Second excerpt",
            comment: "Make this concise",
            start: 30,
            end: 44,
            prefix: "before ",
            suffix: " after"
        ))

        let draft = "Compare \(first.serializedMarkdown) with \(second.serializedMarkdown) and again \(first.serializedMarkdown)."
        let expanded = AssistantCitation.expandForProvider(draft)

        #expect(expanded.contains("Compare [assistant-quote-1] with [assistant-quote-2] and again [assistant-quote-1]."))
        #expect(expanded.contains("<assistant_citations>"))
        #expect(expanded.contains("</assistant_citations>"))
        #expect(expanded.contains("Each optional citation.comment is a user-authored request or comment about that quote"))
        #expect(expanded.contains("\\u003cscript\\u003e \\u0026 \\u003e"))

        // Idempotent if already expanded
        #expect(AssistantCitation.expandForProvider(expanded) == expanded)

        // Parse expanded provider format back into structured segments
        let parsed = AssistantCitation.parseMessage(expanded)
        #expect(parsed.hasCitations)
        #expect(parsed.citations == [first, second, first])
        #expect(parsed.segments == [
            .text("Compare "),
            .citation(first),
            .text(" with "),
            .citation(second),
            .text(" and again "),
            .citation(first),
            .text(".")
        ])

        // Lossless contraction back to draft links
        #expect(AssistantCitation.contractToDraftLinks(expanded) == draft)
    }

    @Test
    func selectorCreatesAndFindsUniqueAndContextDisambiguatedPassagesAcrossWhitespace() throws {
        let raw = "Alpha beta.\n\nRepeat   phrase here.\n\nAnother paragraph.\n\nRepeat phrase there."
        let nsRaw = raw as NSString
        let secondOccurrence = nsRaw.range(of: "Repeat phrase there.")
        let targetRange = NSRange(location: secondOccurrence.location, length: ("Repeat phrase" as NSString).length)

        let selector = try #require(AssistantCitation.createSelector(
            in: raw,
            rawUTF16Start: targetRange.location,
            rawUTF16End: targetRange.location + targetRange.length
        ))
        #expect(selector.text == "Repeat phrase")
        #expect(selector.suffix.hasPrefix(" there."))

        let foundRaw = try #require(AssistantCitation.findRawUTF16Range(in: raw, selector: selector))
        #expect(foundRaw == targetRange)

        // Ambiguous repeated text with empty/identical context must return nil instead of guessing
        let ambiguousRaw = "foo bar foo bar"
        let ambiguousSelector = AssistantTextSelector(text: "foo", start: 99, end: 102, prefix: "", suffix: " bar")
        #expect(AssistantCitation.findRawUTF16Range(in: ambiguousRaw, selector: ambiguousSelector) == nil)
    }

    @Test
    func queuedDisplayTextAndAttentionPreviewHideRawCitationMarkup() throws {
        let citation = try #require(AssistantCitation(
            environmentId: "hermes",
            threadId: "main",
            messageId: "msg-1",
            text: "Deploy after tests pass",
            start: 0,
            end: 23,
            prefix: "",
            suffix: ""
        ))
        let draft = "Please check \(citation.serializedMarkdown) tonight."
        let queued = QueuedChatMessage(text: draft)
        #expect(queued.displayText == "Please check “Deploy after tests pass” tonight.")

        let expanded = AssistantCitation.expandForProvider(draft)
        let preview = WorkspaceAttention.preview(expanded)
        #expect(preview == "Please check “Deploy after tests pass” tonight.")
    }
}
