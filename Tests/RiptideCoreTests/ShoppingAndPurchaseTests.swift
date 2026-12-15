import Foundation
import Testing
@testable import RiptideCore

struct ShoppingAndPurchaseTests {
    @Test func parsesWrappedShoppingShelfAndRejectsUnsafeURLs() {
        let json = """
        {
          "title": "Coffee makers under £50",
          "items": [
            {
              "id": "aeropress",
              "title": "AeroPress Original",
              "price": "£34.99",
              "merchant": "Amazon UK",
              "summary": "Compact immersion brewer, easy to clean.",
              "url": "https://www.amazon.co.uk/dp/B0047BIWSK",
              "image_url": "https://m.media-amazon.com/images/I/example.jpg",
              "badge": "Best pick",
              "variant": "Clear",
              "rating": "4.8 ★"
            },
            {
              "title": "Bad scheme item",
              "price": "£1.00",
              "summary": "Should be ignored",
              "url": "javascript:alert(1)"
            }
          ]
        }
        """
        let shelf = ShoppingShelf(jsonSource: json)
        #expect(shelf != nil)
        #expect(shelf?.title == "Coffee makers under £50")
        #expect(shelf?.items.count == 1)
        let item = shelf?.items[0]
        #expect(item?.title == "AeroPress Original")
        #expect(item?.price == "£34.99")
        #expect(item?.merchant == "Amazon UK")
        #expect(item?.badge == "Best pick")
        #expect(item?.imageURL?.scheme == "https")
        #expect(item?.checkoutPrompt.contains("AeroPress Original") == true)
        #expect(item?.checkoutPrompt.contains("purchase approval") == true)
    }

    @Test func parsesBareArrayShoppingShelfAndDerivesMerchantHost() {
        let json = """
        [
          {
            "title": "V60 Dripper",
            "price": "£18.50",
            "summary": "Ceramic 02 cone dripper.",
            "url": "https://www.johnlewis.com/hario-v60",
            "image_url": "http://insecure.example/img.png"
          }
        ]
        """
        let shelf = ShoppingShelf(jsonSource: json)
        #expect(shelf?.title == nil)
        #expect(shelf?.items.count == 1)
        #expect(shelf?.items[0].merchant == "johnlewis.com")
        #expect(shelf?.items[0].imageURL == nil)
    }

    @Test func parsesPurchaseApprovalInvitationOnlyFromStructuredClarification() {
        let valid = PermissionRequest(
            id: UUID(),
            sessionID: "s1",
            title: "Approve £34.99 purchase at Amazon UK",
            options: [
                .init(id: "choice-0", name: "Approve purchase: pm_abc123456789", kind: "allow_once"),
                .init(id: "skip", name: "Skip", kind: "reject_once"),
            ],
            toolCallID: "clarify-123"
        )
        let parsed = PurchaseApprovalInvitation(valid)
        #expect(parsed?.mandateID == "pm_abc123456789")
        #expect(parsed?.optionID == "choice-0")

        let invalid = PermissionRequest(
            id: UUID(),
            sessionID: "s1",
            title: "Approve purchase",
            options: [
                .init(id: "choice-0", name: "Approve purchase: ../bad", kind: "allow_once"),
                .init(id: "skip", name: "Skip", kind: "reject_once"),
            ],
            toolCallID: "tool-123"
        )
        #expect(PurchaseApprovalInvitation(invalid) == nil)
    }

    @Test func purchaseMandateSigningMessageMatchesAgentSignetDomain() {
        let mandate = PurchaseMandate(
            mandateID: "pm_test12345678",
            mandateSHA256: String(repeating: "a", count: 64),
            verificationCode: "AAAA-AAAA",
            status: "pending",
            merchant: "Amazon UK",
            groundedURL: "https://www.amazon.co.uk/checkout",
            groundedOrigin: "https://www.amazon.co.uk",
            items: [PurchaseLineItem(title: "AeroPress", quantity: 1, unitPrice: "£34.99")],
            totalMinor: 3499,
            currency: "GBP",
            totalDisplay: "£34.99"
        )
        let expected = "agent-signet.purchase.v1\n" + String(repeating: "a", count: 64) + "\npm_test12345678"
        #expect(String(data: mandate.signingMessage, encoding: .utf8) == expected)
        #expect(mandate.completionPrompt.contains("pm_test12345678"))
        #expect(mandate.completionPrompt.contains("execute_approved_purchase"))
        #expect(mandate.completionPrompt.contains("£34.99"))
    }

    @Test func parsesInlinePurchaseApprovalBlockOnlyWithValidMandateID() {
        let snake = PurchaseApprovalBlock(jsonSource: "{\"mandate_id\": \"pm_abc123456789\"}")
        #expect(snake?.mandateID == "pm_abc123456789")

        let camel = PurchaseApprovalBlock(jsonSource: "{\"mandateId\": \"pm_xyz_987654321\"}")
        #expect(camel?.mandateID == "pm_xyz_987654321")

        #expect(PurchaseApprovalBlock(jsonSource: "{\"mandate_id\": \"../etc/passwd\"}") == nil)
        #expect(PurchaseApprovalBlock(jsonSource: "{\"mandate_id\": \"pm_short\"}") == nil)
        #expect(PurchaseApprovalBlock(jsonSource: "{\"price\": \"£1.00\"}") == nil)
        #expect(PurchaseApprovalBlock(jsonSource: "not json") == nil)
    }

    @Test func fixtureTransportSupportsPurchaseMandateReadAndDecision() async throws {
        let target = AgentTarget(id: "hermes", name: "Hermes", mainSessionID: "demo-hermes-main", cwd: "/demo")
        let transport = try FixtureTransport(target: target, pace: .milliseconds(10), shoppingDemo: true, purchaseScreenshotData: Data("png".utf8))
        let client = ACPClient(transport: transport)
        let mandate = try await client.readPurchaseMandate("pm_fixture01aero")
        #expect(mandate.mandateID == "pm_fixture01aero")
        #expect(mandate.merchant == "Amazon UK")
        #expect(mandate.totalDisplay == "£34.99")
        #expect(mandate.verificationCode == "7F4C-29A1")
        #expect(mandate.screenshotData == Data("png".utf8))
        #expect(!mandate.isExpired())

        let approved = try await client.decidePurchaseMandate(
            mandate.mandateID,
            approve: true,
            mandateSHA256: mandate.mandateSHA256,
            signatureBase64: "c2ln",
            publicKeyBase64: "cHVi",
            deviceID: "ios-test",
            authMethod: "device_passcode_keychain"
        )
        #expect(approved.status == "approved")
        #expect(approved.verificationCode == "7F4C-29A1")
    }

    @Test func parsesPurchaseApprovalCompletionPromptStrictly() {
        let realPrompt = """
        Approved purchase pm_av8AZ9GsPgqtE_zgVns6AQ (#0760-EEBF) for £280.00 at Astrid & Miyu. Call execute_approved_purchase(mandate_id="pm_av8AZ9GsPgqtE_zgVns6AQ") now to complete the order.
        """
        let parsed = PurchaseApprovalSubmission.parse(realPrompt)
        #expect(parsed == PurchaseApprovalSubmission(
            mandateID: "pm_av8AZ9GsPgqtE_zgVns6AQ",
            verificationCode: "0760-EEBF",
            totalDisplay: "£280.00",
            merchant: "Astrid & Miyu"
        ))
        #expect(parsed?.displaySummary == "Approved £280.00 at Astrid & Miyu")

        let dottedMerchant = PurchaseMandate(
            mandateID: "pm_test12345678",
            mandateSHA256: String(repeating: "b", count: 64),
            verificationCode: "7F4C-29A1",
            status: "approved",
            merchant: "Home at Last Ltd.",
            groundedURL: "https://example.co.uk/checkout",
            groundedOrigin: "https://example.co.uk",
            items: [PurchaseLineItem(title: "Lamp", quantity: 1, unitPrice: "£45.00")],
            totalMinor: 4500,
            currency: "GBP",
            totalDisplay: "£45.00"
        )
        let roundTripped = PurchaseApprovalSubmission.parse(dottedMerchant.completionPrompt)
        #expect(roundTripped == dottedMerchant.approvalSubmission)

        let stamped = SenderAttribution.stamp(realPrompt, sender: "Skye")
        let attributed = PurchaseApprovalSubmission.parseAttributed(stamped)
        #expect(attributed?.sender == "Skye")
        #expect(attributed?.submission == parsed)

        let mismatchedID = """
        Approved purchase pm_1111111111 (#0760-EEBF) for £280.00 at Astrid & Miyu. Call execute_approved_purchase(mandate_id="pm_2222222222") now to complete the order.
        """
        #expect(PurchaseApprovalSubmission.parse(mismatchedID) == nil)
        #expect(PurchaseApprovalSubmission.parse("Approved purchase for £280.00 at Astrid & Miyu") == nil)
        #expect(PurchaseApprovalSubmission.parse("I approved the purchase") == nil)

        let queued = QueuedChatMessage(text: realPrompt)
        #expect(queued.displayText == "Approved £280.00 at Astrid & Miyu")
        #expect(NotificationPreviewText.preview(for: stamped) == "Approved £280.00 at Astrid & Miyu")
    }

    @Test func humanizesPurchaseApprovalToolActivityTitles() {
        #expect(ToolActivity(id: "1", title: "execute_approved_purchase", status: "in_progress").displayTitle == "Completing approved purchase")
        #expect(ToolActivity(id: "2", title: "mcp.riptide_hermes_browser.execute_approved_purchase", status: "completed").displayTitle == "Completed approved purchase")
        #expect(ToolActivity(id: "3", title: "hermes_browser:execute_approved_purchase", status: "failed").displayTitle == "Could not complete purchase")
        #expect(ToolActivity(id: "4", title: "mcp.riptide_hermes_browser.request_purchase_approval", status: "in_progress").displayTitle == "Preparing purchase approval")
        #expect(ToolActivity(id: "5", title: "mcp.riptide_hermes_browser.request_purchase_approval", status: "completed").displayTitle == "Prepared purchase approval")
        #expect(ToolActivity(id: "6", title: "Read file", status: "completed").displayTitle == "Read file")
        #expect(ToolActivity(id: "7", title: "   ", status: "completed").displayTitle == nil)
    }

    @Test func tracksActivePurchaseApprovalUntilAssistantRepliesOrTurnEnds() {
        let prompt = """
        Approved purchase pm_av8AZ9GsPgqtE_zgVns6AQ (#0760-EEBF) for £280.00 at Astrid & Miyu. Call execute_approved_purchase(mandate_id="pm_av8AZ9GsPgqtE_zgVns6AQ") now to complete the order.
        """
        var transcript = Transcript()
        transcript.apply(.message(sessionID: "s1", messageID: "u1", role: .user, text: prompt, timestamp: nil))

        let active = transcript.activePurchaseApproval(working: true)
        #expect(active?.submission.merchant == "Astrid & Miyu")
        #expect(active?.submission.totalDisplay == "£280.00")
        #expect(transcript.activePurchaseApproval(working: false) == nil)

        // Tool calls and ephemeral assistant progress keep the approval turn active.
        transcript.apply(.tool(sessionID: "s1", activity: ToolActivity(id: "t1", title: "mcp.riptide_hermes_browser.execute_approved_purchase", status: "in_progress")))
        transcript.apply(.assistantProgress(sessionID: "s1", messageID: "p1", text: "Submitting order…"))
        #expect(transcript.activePurchaseApproval(working: true)?.entryID == active?.entryID)

        // Once a real assistant reply lands, the approval is no longer pending completion.
        transcript.apply(.message(sessionID: "s1", messageID: "a1", role: .assistant, text: "Order placed at Astrid & Miyu.", timestamp: nil))
        #expect(transcript.activePurchaseApproval(working: true) == nil)
    }
}
