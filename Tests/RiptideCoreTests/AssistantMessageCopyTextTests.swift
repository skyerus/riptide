import RiptideCore
import Testing

struct AssistantMessageCopyTextTests {
    @Test func preservesPlainMarkdownAndCodeBlocks() {
        let source = """
        No—right now job `3f90db9eeeda` is set to deliver to `bot-chat:default`.

        ```swift
        let answer = 42
        ```
        """
        #expect(AssistantMessageCopyText.copyableText(from: source) == source)
    }

    @Test func trimsOuterWhitespaceOnly() {
        let source = "\n  Hello from Hermes.\n\nSecond paragraph.  \n"
        #expect(AssistantMessageCopyText.copyableText(from: source) == "Hello from Hermes.\n\nSecond paragraph.")
    }

    @Test func stripsRenderedUICardFencesButKeepsSurroundingProse() {
        let source = """
        Scheduled your daily briefing.

        ```job-card
        {
          "job_id": "job_morning_brief",
          "action": "created",
          "name": "Morning GitHub & Gmail briefing",
          "schedule": "Daily at 09:00",
          "status": "active"
        }
        ```

        Want me to adjust the time?
        """
        let expected = """
        Scheduled your daily briefing.

        Want me to adjust the time?
        """
        #expect(AssistantMessageCopyText.copyableText(from: source) == expected)
    }

    @Test func returnsEmptyForCardOnlyMessage() {
        let source = """
        ```purchase-approval
        {"mandate_id": "pm_12345678abcd"}
        ```
        """
        #expect(AssistantMessageCopyText.copyableText(from: source).isEmpty)
    }

    @Test func preservesMalformedCardFenceAndNestedExampleInsideOuterCodeBlock() {
        let malformed = """
        Invalid example:

        ```action-card
        not valid json
        ```
        """
        #expect(AssistantMessageCopyText.copyableText(from: malformed) == malformed)

        let nested = """
        ````markdown
        ```purchase-approval
        {"mandate_id": "pm_12345678abcd"}
        ```
        ````
        """
        #expect(AssistantMessageCopyText.copyableText(from: nested) == nested)
    }
}
