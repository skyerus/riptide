import RiptideCore

struct CodexConversationSearch: Sendable {
    let query: String
    let matches: [Match]
    let failed: Bool

    struct Match: Sendable {
        let id: WorkspaceChatID
        let result: CodexChatSearchResult
    }

    @MainActor
    static func find(_ query: String, in workspace: WorkspaceState) async -> Self {
        let endpoints = workspace.agents.compactMap { agent in
            workspace.codexEndpoint(for: agent.id).map { (agent.id, $0) }
        }
        var matches: [Match] = []
        var failed = false
        for offset in stride(from: 0, to: endpoints.count, by: 4) {
            if Task.isCancelled { break }
            await withTaskGroup(of: [Match]?.self) { group in
                for (workspaceID, endpoint) in endpoints.dropFirst(offset).prefix(4) {
                    group.addTask {
                        let client = endpoint.makeClient()
                        let results = try? await client.searchSavedChats(query)
                        await client.close()
                        return results?.prefix(30).map {
                            Match(id: .init(workspace: workspaceID, chat: $0.id), result: $0)
                        }
                    }
                }
                for await result in group {
                    if let result { matches += result }
                    else { failed = true }
                }
            }
        }
        matches.sort { lhs, rhs in
            if lhs.result.chat.updatedAt != rhs.result.chat.updatedAt {
                return (lhs.result.chat.updatedAt ?? .distantPast) > (rhs.result.chat.updatedAt ?? .distantPast)
            }
            if lhs.id.workspace != rhs.id.workspace { return lhs.id.workspace < rhs.id.workspace }
            return lhs.id.chat < rhs.id.chat
        }
        return Self(query: query, matches: Array(matches.prefix(30)), failed: failed)
    }
}
