import Foundation
import Testing
@testable import RiptideCore

struct ActionCardTests {
    @Test func parsesCompleteActionCardJSON() {
        let json = """
        {
          "card_id": "card_post_01",
          "kind": "approval",
          "title": "Tomorrow’s launch post",
          "subtitle": "Scheduled · 09:00 GMT",
          "badge": "X Feed",
          "body": "Built for fast review — tap approve or edit inline.",
          "metadata": [
            { "label": "Channel", "value": "@sablehouse" },
            { "label": "Window", "value": "09:00 GMT" }
          ],
          "media": [
            {
              "label": "View draft asset",
              "url": "https://example.com/posts/launch-01",
              "image_url": "https://images.example.com/launch-01.png"
            }
          ],
          "editable_text": {
            "label": "Post copy",
            "value": "Design that holds up at 2x zoom.",
            "placeholder": "Edit post copy…"
          },
          "actions": [
            { "id": "approve_schedule", "label": "Approve & Schedule", "style": "primary" },
            { "id": "edit", "label": "Edit", "style": "secondary", "collects_input": true, "input_placeholder": "Revise copy…" },
            { "id": "post_now", "label": "Post now", "style": "secondary" },
            { "id": "skip", "label": "Skip", "style": "destructive" }
          ]
        }
        """

        let card = ActionCard(jsonSource: json)
        #expect(card != nil)
        #expect(card?.id == "card_post_01")
        #expect(card?.kind == .approval)
        #expect(card?.title == "Tomorrow’s launch post")
        #expect(card?.subtitle == "Scheduled · 09:00 GMT")
        #expect(card?.badge == "X Feed")
        #expect(card?.metadata.count == 2)
        #expect(card?.media.count == 1)
        #expect(card?.media.first?.url?.absoluteString == "https://example.com/posts/launch-01")
        #expect(card?.media.first?.imageURL?.absoluteString == "https://images.example.com/launch-01.png")
        #expect(card?.editableText?.value == "Design that holds up at 2x zoom.")
        #expect(card?.actions.map(\.id) == ["approve_schedule", "edit", "post_now", "skip"])
        #expect(card?.actions[1].collectsInput == true)
        #expect(card?.actions[3].style == .destructive)
    }

    @Test func infersDefaultKindActionsAndDeterministicIDWhenOmitted() {
        let approval = ActionCard(jsonSource: #"{"title": "Deploy v2.4"}"#)
        #expect(approval?.kind == .approval)
        #expect(approval?.id.hasPrefix("card_") == true)
        #expect(approval?.actions.map(\.id) == ["approve", "edit", "reject"])

        // Same JSON produces the same deterministic card ID across re-renders
        let approvalAgain = ActionCard(jsonSource: #"{"title": "Deploy v2.4"}"#)
        #expect(approval?.id == approvalAgain?.id)

        let review = ActionCard(jsonSource: #"{"kind": "review", "title": "Check brief"}"#)
        #expect(review?.actions.map(\.id) == ["approve", "request_changes", "dismiss"])

        let input = ActionCard(jsonSource: #"{"kind": "input", "title": "Add note"}"#)
        #expect(input?.actions.map(\.id) == ["submit", "cancel"])

        let info = ActionCard(jsonSource: #"{"kind": "info", "title": "Status"}"#)
        #expect(info?.actions.isEmpty == true)

        let choice = ActionCard(jsonSource: #"{"kind": "choice", "title": "Pick one"}"#)
        #expect(choice?.actions.isEmpty == true)
    }

    @Test func rejectsMalformedJSONEmptyTitleAndInvalidIdentifiers() {
        #expect(ActionCard(jsonSource: "not json") == nil)
        #expect(ActionCard(jsonSource: "{}") == nil)
        #expect(ActionCard(jsonSource: #"{"title": "   "}"#) == nil)
        #expect(ActionCard(jsonSource: #"{"title": "Ok", "kind": "unknown_kind"}"#) == nil)
        #expect(ActionCard(jsonSource: #"{"title": "Ok", "card_id": "bad id!"}"#) == nil)
        #expect(ActionCard(jsonSource: #"{"title": "Ok", "actions": [{"id": "a", "label": "One"}, {"id": "a", "label": "Dup"}]}"#) == nil)
        #expect(ActionCard(jsonSource: #"{"title": "Ok", "actions": [{"id": "a", "label": "One", "style": "invalid"}]}"#) == nil)
        #expect(ActionCard(jsonSource: #"{"title": "Ok", "editable_text": {"label": "No value"}}"#) == nil)
    }

    @Test func sanitizesMediaURLsAndDropsUnsafeSchemes() {
        let json = """
        {
          "card_id": "card_media_01",
          "title": "Asset check",
          "media": [
            { "label": "XSS", "url": "javascript:alert(1)", "image_url": "file:///etc/passwd" },
            { "label": "Data URI", "url": "https://example.com/ok", "image_url": "data:image/png;base64,AAAA" },
            { "label": "Clean", "url": "http://example.org/doc", "image_url": "https://cdn.example.org/img.png" }
          ]
        }
        """
        let card = ActionCard(jsonSource: json)
        #expect(card != nil)
        #expect(card?.media.count == 2)
        #expect(card?.media[0].url?.absoluteString == "https://example.com/ok")
        #expect(card?.media[0].imageURL == nil)
        #expect(card?.media[1].url?.absoluteString == "http://example.org/doc")
        #expect(card?.media[1].imageURL?.absoluteString == "https://cdn.example.org/img.png")
    }

    @Test func roundTripsActionCardSubmissionWithEscapedLabelsAndEditedBody() {
        let submission = ActionCardSubmission(
            cardID: "card_post_01",
            actionID: "edit",
            actionLabel: #"Edit "Hero" \ Copy"#,
            submittedText: "Updated line 1\nUpdated line 2"
        )
        let prompt = submission.formattedPrompt()
        #expect(prompt.hasPrefix(#"[Riptide action: card=card_post_01 action=edit label="Edit \"Hero\" \\ Copy"]"#))

        let parsed = ActionCardSubmission.parse(prompt)
        #expect(parsed == submission)
        #expect(parsed?.submittedText == "Updated line 1\nUpdated line 2")
        #expect(parsed?.displaySummary == #"Edit "Hero" \ Copy · Updated line 1"#)

        // Plain user text is never mistaken for an action submission
        #expect(ActionCardSubmission.parse("Approve & Schedule") == nil)
        #expect(ActionCardSubmission.parse("[Riptide action: card=bad id action=ok label=\"Ok\"]") == nil)
    }

    @Test func resolvesMultiCardMultiUserTranscriptAndPreventsOverwrite() {
        var transcript = Transcript()
        transcript.apply(.message(sessionID: "s1", messageID: "digest-1", role: .assistant, text: """
            Two items ready for review:

            ```action-card
            {"card_id": "card_1", "title": "Hero carousel post"}
            ```

            ```action-card
            {"card_id": "card_2", "title": "Case study teaser"}
            ```
            """))

        // Skye approves card #1 via authenticated multi-user wire header
        let skyeAction = ActionCardSubmission(
            cardID: "card_1",
            actionID: "approve_schedule",
            actionLabel: "Approve & Schedule"
        ).formattedPrompt()
        transcript.apply(.message(
            sessionID: "s1",
            messageID: "u1",
            role: .user,
            text: SenderAttribution.stamp(skyeAction, sender: "Skye")
        ))

        // Even if someone later submits another response for card_1, the first resolution wins
        let ericLateAction = ActionCardSubmission(
            cardID: "card_1",
            actionID: "skip",
            actionLabel: "Skip"
        ).formattedPrompt()
        transcript.apply(.message(
            sessionID: "s1",
            messageID: "u2",
            role: .user,
            text: SenderAttribution.stamp(ericLateAction, sender: "Eric")
        ))

        let resolutions = ActionCardResolution.resolve(entries: transcript.entries)
        #expect(resolutions.count == 1)

        let card1 = resolutions["card_1"]
        #expect(card1?.actionID == "approve_schedule")
        #expect(card1?.actionLabel == "Approve & Schedule")
        #expect(card1?.senderName == "Skye")
        #expect(card1?.statusSummary == "Approve & Schedule · Skye")

        // Card #2 remains unresolved and actionable for Eric
        #expect(resolutions["card_2"] == nil)
    }

    @Test func resolvesRawWireMessagesWithEditedTextAcrossHarnesses() {
        let edited = ActionCardSubmission(
            cardID: "card_2",
            actionID: "edit",
            actionLabel: "Edit",
            submittedText: "Tighter headline for the release note."
        ).formattedPrompt()

        let resolutions = ActionCardResolution.resolve(messages: [
            (sender: nil, text: SenderAttribution.stamp(edited, sender: "Eric")),
            (sender: "Skye", text: "Looks good to me!"),
        ])

        #expect(resolutions["card_2"]?.senderName == "Eric")
        #expect(resolutions["card_2"]?.actionID == "edit")
        #expect(resolutions["card_2"]?.submittedText == "Tighter headline for the release note.")
        #expect(resolutions["card_2"]?.statusSummary == "Edit · Eric")
    }
}
