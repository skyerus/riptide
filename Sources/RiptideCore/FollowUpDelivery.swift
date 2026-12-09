import Foundation

public enum FollowUpPreferences {
    public static let alwaysSteerKey = "chat.always-steer"
}

public enum FollowUpSubmission: String, Sendable, Equatable {
    case send = "Send"
    case steer = "Steer"
    case queue = "Queue"
}

public enum FollowUpAction: Sendable, Equatable {
    case send
    case steer
    case queue
    case steerUnavailable

    public var submission: FollowUpSubmission {
        switch self {
        case .send:
            .send
        case .steer, .steerUnavailable:
            .steer
        case .queue:
            .queue
        }
    }
}

public struct FollowUpPlan: Sendable, Equatable {
    public let primary: FollowUpAction
    public let alternate: FollowUpAction?

    public init(primary: FollowUpAction, alternate: FollowUpAction? = nil) {
        self.primary = primary
        self.alternate = alternate
    }
}

public enum FollowUpPolicy {
    /// Resolves primary and alternate follow-up delivery across ACP, Codex, and future runtimes.
    /// When `alwaysSteer` is enabled, queuing is disabled and no queue fallback or alternate is offered.
    public static func resolve(
        working: Bool,
        canSteer: Bool,
        alwaysSteer: Bool,
        preferQueueByDefault: Bool = false
    ) -> FollowUpPlan {
        guard working else { return FollowUpPlan(primary: .send, alternate: nil) }
        if alwaysSteer {
            return FollowUpPlan(primary: canSteer ? .steer : .steerUnavailable, alternate: nil)
        }
        guard canSteer else { return FollowUpPlan(primary: .queue, alternate: nil) }
        if preferQueueByDefault {
            return FollowUpPlan(primary: .queue, alternate: .steer)
        }
        return FollowUpPlan(primary: .steer, alternate: .queue)
    }
}
