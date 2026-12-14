import Foundation
import Testing
@testable import RiptideCore

struct SignetCronMandatesTests {
    @Test func parsesValidCronMandateBlockAndRejectsCatchAllWildcards() {
        let validJSON = """
        {
          "agent_id": "vps-sable-accountant",
          "job_id": "848fa4709662",
          "name": "Weekly Reconciliation",
          "schedule": "Mondays at 08:00",
          "max_writes_per_run": 25,
          "allowed_tools": [
            "freeagent/sable:create_bank_transaction_explanation",
            "freeagent/sable:update_bank_transaction_explanation"
          ],
          "instruction": "Match transactions against verified receipts.",
          "reason": "Allows weekly updates under Judge oversight."
        }
        """
        let block = SignetCronMandateBlock(jsonSource: validJSON)
        #expect(block != nil)
        #expect(block?.agentID == "vps-sable-accountant")
        #expect(block?.jobID == "848fa4709662")
        #expect(block?.allowedTools.count == 2)
        #expect(block?.maxWritesPerRun == 25)
        #expect(block?.schedule == "Mondays at 08:00")

        for badTool in ["*", "*:*", "*/*", "*/*:*", "*/delete_all", "*:update_anything", "mcp:*"] {
            let badJSON = """
            {
              "job_id": "j1",
              "name": "Bad",
              "allowed_tools": ["\(badTool)"],
              "instruction": "Anything"
            }
            """
            #expect(SignetCronMandateBlock(jsonSource: badJSON) == nil)
        }
    }

    @Test func labelsToolsHumanReadably() {
        let d1 = SignetToolLabeler.describe("freeagent/sable:update_bank_transaction_explanation")
        #expect(d1.service == "FreeAgent (sable)")
        #expect(d1.action == "Update Bank Transaction Explanation")
        #expect(d1.integrationID == "freeagent")

        let d2 = SignetToolLabeler.describe("google-gmail/personal:create_draft")
        #expect(d2.service == "Gmail")
        #expect(d2.action == "Create Draft")
    }

    @Test func copyTextExcludesRenderedCronMandateBlock() {
        let md = """
        Review and seal below:

        ```signet-cron-mandate
        {"job_id":"job_1","name":"Brief","allowed_tools":["slack/work:post_message"],"instruction":"Post summary."}
        ```
        """
        let copied = AssistantMessageCopyText.copyableText(from: md)
        #expect(copied == "Review and seal below:")
    }
}
