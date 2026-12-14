import Foundation
import Testing
@testable import RiptideCore

struct NotificationPreviewTextTests {
    @Test func stripsHeadingsAndInlineMarkdownFormatting() {
        #expect(
            NotificationPreviewText.preview(
                for: "### 1. Cron Signet permissions — **No mandates needed for my crons**"
            ) == "1. Cron Signet permissions — No mandates needed for my crons"
        )
        #expect(
            NotificationPreviewText.preview(
                for: "### Heading with closing hashes ###"
            ) == "Heading with closing hashes"
        )
        #expect(
            NotificationPreviewText.preview(
                for: "Updated *Host* and _RiptideCore_ with ***all checks*** and ~~old code~~"
            ) == "Updated Host and RiptideCore with all checks and old code"
        )
        #expect(
            NotificationPreviewText.preview(
                for: "Keep `signet_cron_mandate`, `**literal**`, snake_case_name, Array<String>, and 2 * 3 = 6 intact"
            ) == "Keep signet_cron_mandate, **literal**, snake_case_name, Array<String>, and 2 * 3 = 6 intact"
        )
    }

    @Test func rendersLinksImagesAutolinksEscapesAndHtmlTags() {
        #expect(
            NotificationPreviewText.preview(
                for: #"See [**Swift Docs**](https://en.wikipedia.org/wiki/Swift_(programming_language) "Swift") and ![Badge](https://example.com/a.png)"#
            ) == "See Swift Docs and Badge"
        )
        #expect(
            NotificationPreviewText.preview(
                for: "[![Build](https://img.example/b.svg)](https://example.com) <https://riptide.app> <mailto:ops@riptide.app>"
            ) == "Build https://riptide.app ops@riptide.app"
        )
        #expect(
            NotificationPreviewText.preview(
                for: #"1\. Escaped \*stars\* &amp; <strong>HTML</strong><br/>tags"#
            ) == "1. Escaped *stars* & HTML tags"
        )
    }

    @Test func skipsStructuralLinesCommentsTablesAndCardFences() {
        #expect(
            NotificationPreviewText.preview(
                for: "<!-- hidden\ncomment -->\n---\n![](https://example.com/hero.png)\n> - [x] **Deploy finished**\nSecond line"
            ) == "✓ Deploy finished"
        )
        #expect(
            NotificationPreviewText.preview(
                for: "| Check | Result |\n| --- | :---: |\n| Build | Pass |"
            ) == "Check · Result"
        )
        #expect(
            NotificationPreviewText.preview(
                for: "| --- | --- |\n| Build | **Pass** |"
            ) == "Build · Pass"
        )
        #expect(
            NotificationPreviewText.preview(
                for: """
                ```shopping
                {"title": "Desk Lamps", "items": [{"title": "Lamp A", "price": "£49", "summary": "Warm LED", "url": "https://example.com/a"}]}
                ```

                Here are the **top picks** for your desk.
                """
            ) == "Here are the top picks for your desk."
        )
        #expect(
            NotificationPreviewText.preview(
                for: """
                ```shopping
                {"title": "Desk Lamps", "items": [{"title": "Lamp A", "price": "£49", "summary": "Warm LED", "url": "https://example.com/a"}]}
                ```
                """
            ) == "Desk Lamps"
        )
        #expect(
            NotificationPreviewText.preview(
                for: """
                ```bash
                # keep bash comment intact
                git status
                ```
                """
            ) == "# keep bash comment intact"
        )
    }

    @Test func rendersCronInvocationsAndTruncatedIncomingNotificationBodies() {
        #expect(
            NotificationPreviewText.preview(
                for: """
                [cronjob "Morning Brief" output]
                # Cron Job: Morning Brief
                **Job ID:** job-123
                ---
                ### **3 items** ready for review
                More details below.
                """
            ) == "Morning Brief: 3 items ready for review"
        )
        #expect(
            NotificationPreviewText.renderedNotificationBody(
                "### 1. Cron Signet permissions — **No mandates needed for my…"
            ) == "1. Cron Signet permissions — No mandates needed for my…"
        )
        #expect(NotificationPreviewText.renderedNotificationBody("Approval needed") == "Approval needed")
        #expect(NotificationPreviewText.renderedNotificationBody("Waiting for your input") == "Waiting for your input")
        #expect(NotificationPreviewText.renderedNotificationBody("Reply ready") == "Reply ready")
    }
}
