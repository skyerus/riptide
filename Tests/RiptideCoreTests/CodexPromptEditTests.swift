import Testing
@testable import RiptideCore

struct CodexPromptEditTests {
    @Test func recognizesLegacyAndCurrentPlainTextPrompts() throws {
        for block: JSON in [
            ["type": "text", "text": "Summarize the changes."],
            ["type": "text", "text": "Summarize the changes.", "text_elements": .array([])],
            ["type": "text", "text": "Summarize the changes.", "textElements": .array([])],
        ] {
            let prompt = try #require(CodexChatMessage(Self.userMessage([block])))
            #expect(prompt.isPlainTextPrompt)
            #expect(prompt.text == "Summarize the changes.")
        }
    }

    @Test func excludesDraftsWithAttachmentsOrStructuredInput() throws {
        let text: JSON = ["type": "text", "text": "Summarize the changes."]
        let media: JSON = ["type": "localImage", "path": "/workspace/photo.jpg"]
        let skill: JSON = ["type": "skill", "name": "review"]
        let mention: JSON = ["type": "mention", "name": "Issue Board", "path": "plugin://issue-board"]
        for content: [JSON] in [
            [text, media], [text, skill], [text, mention], [text, text],
            [["type": "text", "text": "   "]],
            [["type": "text", "text": "Summarize the changes.", "text_elements": .array([[:]])]],
        ] {
            let prompt = try #require(CodexChatMessage(Self.userMessage(content)))
            #expect(!prompt.isPlainTextPrompt)
        }
    }

    private static func userMessage(_ content: [JSON]) -> JSON {
        ["id": "prompt", "type": "userMessage", "content": .array(content)]
    }
}
