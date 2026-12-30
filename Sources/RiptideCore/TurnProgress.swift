import Foundation

public struct TurnPlanStep: Equatable, Sendable {
    public enum State: String, Sendable { case pending, inProgress, completed }

    public let text: String
    public let state: State

    init?(_ item: JSON) {
        guard let text = (item["step"] ?? item["content"])?.string, !text.isEmpty else { return nil }
        self.text = String(text.prefix(280))
        switch item["status"]?.string {
        case "inProgress", "in_progress": state = .inProgress
        case "completed": state = .completed
        default: state = .pending
        }
    }
}
