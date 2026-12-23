import Foundation
import Testing
@testable import RiptideCore

struct CardMarkdownNormalizerTests {
    @Test func recoversInterruptedActionCardSwallowingRetryProseAndValidCard() {
        let corrupted = """
        Here is the breakdown for **Acme Studio** — nothing has been created or sent yet:

        ```action-card
        {
          "card_id": "card_25cad00546f8",
          "kind": "approval",
          "title": "Review Invoice 006 before sending to Sam",
          "subtitle": "Acme Studio website + 1 year hosting · £7,146.67",
          "badge": "£7,146.67 total",

        Nothing has been created or sent yet. Based on the signed agreement, the total is **£7,146.67**.

        ```action-card
        {
          "card_id": "card_25cad00546f8",
          "kind": "approval",
          "title": "Review Invoice 006 before sending to Sam",
          "subtitle": "Acme Studio website + 1 year hosting · £7,146.67",
          "badge": "£7,146.67 total",
          "body": "**Proposed Invoice `006`**\\n\\n- Website build: **£6,666.67**\\n- 12-month hosting: **£480.00**",
          "metadata": [
            { "label": "Recipient", "value": "Sam Rivera (sam@example.com)" },
            { "label": "Total", "value": "£7,146.67 (GBP, no VAT)" }
          ],
          "actions": [
            { "id": "approve_send", "label": "Approve & Send Invoice 006", "style": "primary" },
            { "id": "edit_details", "label": "Change Details", "style": "secondary", "collects_input": true },
            { "id": "cancel", "label": "Cancel", "style": "destructive" }
          ]
        }
        ```
        """

        let normalized = CardMarkdownNormalizer.normalize(corrupted, streaming: false)
        #expect(normalized.contains("Here is the breakdown for **Acme Studio**"))
        #expect(normalized.contains("Nothing has been created or sent yet. Based on the signed agreement"))

        let fenceOpeners = normalized.components(separatedBy: "```action-card").count - 1
        #expect(fenceOpeners == 1)

        // Extract the single action-card fence and confirm it parses as a valid ActionCard.
        let afterOpener = try! #require(normalized.components(separatedBy: "```action-card\n").last)
        let cardBody = try! #require(afterOpener.components(separatedBy: "\n```").first)
        let card = ActionCard(jsonSource: cardBody)
        #expect(card?.id == "card_25cad00546f8")
        #expect(card?.title == "Review Invoice 006 before sending to Sam")
        #expect(card?.actions.map(\.id) == ["approve_send", "edit_details", "cancel"])

        // Copy text strips the recovered card cleanly and keeps only prose.
        let copied = AssistantMessageCopyText.copyableText(from: corrupted)
        #expect(copied.contains("Here is the breakdown for **Acme Studio**"))
        #expect(copied.contains("Nothing has been created or sent yet."))
        #expect(!copied.contains("card_25cad00546f8"))
        #expect(!copied.contains("action-card"))

        // Notification preview extracts clean prose rather than raw JSON.
        let preview = NotificationPreviewText.preview(for: corrupted)
        #expect(preview == "Here is the breakdown for Acme Studio — nothing has been created or sent yet:")
    }

    @Test func recoversAbortedCardTruncatedMidStringOrWithoutNewlineBeforeRetry() {
        let midString = """
        Draft ready:

        ```action-card
        {
          "card_id": "card_mid_01",
          "title": "Review Invoi

        Retried cleanly:

        ```action-card
        {
          "card_id": "card_mid_01",
          "title": "Review Invoice 007"
        }
        ```
        """
        let normalizedMid = CardMarkdownNormalizer.normalize(midString)
        #expect(normalizedMid.components(separatedBy: "```action-card").count - 1 == 1)
        #expect(normalizedMid.contains("Draft ready:"))
        #expect(normalizedMid.contains("Retried cleanly:"))
        #expect(!normalizedMid.contains("Review Invoi\n"))

        // Zero-newline live-stream collision where prose starts right after a JSON comma.
        let glued = """
        ```action-card
        {
          "card_id": "card_glued_01",
          "badge": "£500",Retried reply:

        ```action-card
        {
          "card_id": "card_glued_01",
          "title": "Approve payment"
        }
        ```
        """
        let normalizedGlued = CardMarkdownNormalizer.normalize(glued, streaming: true)
        #expect(normalizedGlued.components(separatedBy: "```action-card").count - 1 == 1)
        #expect(normalizedGlued.contains("Retried reply:"))
        #expect(!normalizedGlued.contains("\"badge\": \"£500\""))
    }

    @Test func recoversMultipleConsecutiveAbortedAttemptsAndDirectRestartWithoutProse() {
        let multiRetry = """
        ```action-card
        {
          "card_id": "card_m1",
        ```action-card
        {
          "card_id": "card_m1",
          "title": "Half
        ```action-card
        {
          "card_id": "card_m1",
          "title": "Final approval"
        }
        ```
        """
        let normalized = CardMarkdownNormalizer.normalize(multiRetry)
        #expect(normalized.components(separatedBy: "```action-card").count - 1 == 1)
        #expect(normalized.contains("\"title\": \"Final approval\""))
        #expect(!normalized.contains("\"Half"))

        let preview = NotificationPreviewText.preview(for: multiRetry)
        #expect(preview == "Final approval")
    }

    @Test func closesForgottenFenceBetweenTwoCardsOrAtEOFOrStuckOnBrace() {
        let twoCards = """
        ```action-card
        {
          "card_id": "card_one",
          "title": "First item"
        }

        ```action-card
        {
          "card_id": "card_two",
          "title": "Second item"
        }
        ```
        """
        let normalizedTwo = CardMarkdownNormalizer.normalize(twoCards)
        #expect(normalizedTwo.components(separatedBy: "```action-card").count - 1 == 2)
        #expect(normalizedTwo.contains("\"title\": \"First item\"\n}\n```"))
        #expect(AssistantMessageCopyText.copyableText(from: twoCards).isEmpty)

        let stuckBrace = """
        ```job-card
        {
          "job_id": "job_1",
          "action": "created",
          "name": "Weekly check",
          "schedule": "Mondays at 09:00"
        }```
        """
        let normalizedStuck = CardMarkdownNormalizer.normalize(stuckBrace, streaming: true)
        #expect(normalizedStuck.hasSuffix("\n}\n```"))
        #expect(AssistantMessageCopyText.copyableText(from: stuckBrace).isEmpty)

        let unclosedEOF = """
        ```action-card
        {
          "card_id": "card_eof",
          "title": "Approve release"
        }
        """
        // Streaming leaves unclosed EOF untouched so live streams wait for the closing fence.
        #expect(CardMarkdownNormalizer.normalize(unclosedEOF, streaming: true) == unclosedEOF)
        // Once complete (streaming: false), valid balanced JSON is closed cleanly.
        #expect(CardMarkdownNormalizer.normalize(unclosedEOF, streaming: false).hasSuffix("\n}\n```"))
    }

    @Test func preservesValidCardsMalformedExamplesQuotedProseAndNestedCodeBlocksVerbatim() {
        let malformed = """
        Invalid example:

        ```action-card
        not valid json
        ```
        """
        #expect(CardMarkdownNormalizer.normalize(malformed) == malformed)

        let nested = """
        ````markdown
        ```action-card
        {"card_id": "x", "title": "Truncated
        ```action-card
        {"card_id": "x", "title": "Example"}
        ```
        ````
        """
        #expect(CardMarkdownNormalizer.normalize(nested) == nested)

        // Quoted prose after a blank line must not be eaten as aborted JSON.
        let quotedProse = """
        ```action-card
        {
          "card_id": "card_q1",
          "badge": "Draft",

        "Nothing was sent yet." Confirm below:

        ```action-card
        {
          "card_id": "card_q1",
          "title": "Send draft"
        }
        ```
        """
        let normalizedQuoted = CardMarkdownNormalizer.normalize(quotedProse)
        #expect(normalizedQuoted.contains("\"Nothing was sent yet.\" Confirm below:"))
        #expect(normalizedQuoted.components(separatedBy: "```action-card").count - 1 == 1)
    }

    @Test func recoversNonActionCardTypesIncludingJobShoppingAndCronMandate() {
        let brokenJob = """
        ```job-card
        {
          "job_id": "job_42",
          "name": "Daily sync",

        Updated your schedule:

        ```job-card
        {
          "job_id": "job_42",
          "action": "updated",
          "name": "Daily sync",
          "schedule": "Daily at 08:00"
        }
        ```
        """
        let normalized = CardMarkdownNormalizer.normalize(brokenJob)
        #expect(normalized.components(separatedBy: "```job-card").count - 1 == 1)
        #expect(normalized.contains("Updated your schedule:"))
        #expect(AssistantMessageCopyText.copyableText(from: brokenJob) == "Updated your schedule:")
    }
}
