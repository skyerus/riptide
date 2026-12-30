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

    @Test func coversProposalEnforcesJobAndAgentMatchAndActiveSealState() {
        let mandate = SignetCronMandateRecord(
            id: "cm_1",
            agentID: "vps-sable-accountant",
            jobID: "job_weekly_reconcile",
            name: "Weekly Reconciliation",
            instruction: "Match transactions against verified receipts.",
            allowedTools: [
                "freeagent/sable:create_bank_transaction_explanation",
                "freeagent/sable:update_bank_transaction_explanation",
            ],
            maxWritesPerRun: 25,
            enabled: true,
            sealed: true,
            sealValid: true,
            sealStatus: "valid",
            expired: false
        )

        let matching = SignetCronMandateBlock(
            agentID: "vps-sable-accountant",
            jobID: "job_weekly_reconcile",
            name: "Weekly Reconciliation",
            allowedTools: ["freeagent/sable:update_bank_transaction_explanation"],
            instruction: "  Match transactions against verified receipts.  ",
            maxWritesPerRun: 25
        )
        #expect(mandate.coversProposal(matching) == true)

        // Nil agentID in proposal still matches by jobID.
        let nilAgentMatching = SignetCronMandateBlock(
            agentID: nil,
            jobID: "job_weekly_reconcile",
            name: "Weekly Reconciliation",
            allowedTools: ["freeagent/sable:update_bank_transaction_explanation"],
            instruction: "Match transactions against verified receipts.",
            maxWritesPerRun: 25
        )
        #expect(mandate.coversProposal(nilAgentMatching) == true)

        // Different jobID MUST NOT be covered even when tools, instruction, and agent match.
        let differentJob = SignetCronMandateBlock(
            agentID: "vps-sable-accountant",
            jobID: "job_other_cron",
            name: "Other Job",
            allowedTools: ["freeagent/sable:update_bank_transaction_explanation"],
            instruction: "Match transactions against verified receipts.",
            maxWritesPerRun: 25
        )
        #expect(mandate.coversProposal(differentJob) == false)

        // Different agentID MUST NOT be covered even when jobID and tools match.
        let differentAgent = SignetCronMandateBlock(
            agentID: "vps-other-agent",
            jobID: "job_weekly_reconcile",
            name: "Weekly Reconciliation",
            allowedTools: ["freeagent/sable:update_bank_transaction_explanation"],
            instruction: "Match transactions against verified receipts.",
            maxWritesPerRun: 25
        )
        #expect(mandate.coversProposal(differentAgent) == false)

        // Inactive, expired, or invalidly sealed mandates never cover any proposal.
        let expiredMandate = SignetCronMandateRecord(
            id: "cm_2",
            agentID: "vps-sable-accountant",
            jobID: "job_weekly_reconcile",
            name: "Weekly Reconciliation",
            instruction: "Match transactions against verified receipts.",
            allowedTools: ["freeagent/sable:update_bank_transaction_explanation"],
            maxWritesPerRun: 25,
            expired: true
        )
        #expect(expiredMandate.coversProposal(matching) == false)

        let invalidSealMandate = SignetCronMandateRecord(
            id: "cm_3",
            agentID: "vps-sable-accountant",
            jobID: "job_weekly_reconcile",
            name: "Weekly Reconciliation",
            instruction: "Match transactions against verified receipts.",
            allowedTools: ["freeagent/sable:update_bank_transaction_explanation"],
            maxWritesPerRun: 25,
            sealValid: false,
            sealStatus: "tampered"
        )
        #expect(invalidSealMandate.coversProposal(matching) == false)
    }
}
