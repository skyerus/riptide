import RiptideCore
import SwiftUI

enum CodexFollowUpPreference: String {
    case steer = "Steer"
    case queue = "Queue"

    static let key = "codexFollowUpPreference"

    func delivery(activeTurnID: String?, queueOnly: Bool, alwaysSteer: Bool = false) -> (primary: CodexPromptDelivery, alternate: CodexPromptDelivery?) {
        let plan = FollowUpPolicy.resolve(
            working: activeTurnID != nil,
            canSteer: activeTurnID != nil && !queueOnly,
            alwaysSteer: alwaysSteer,
            preferQueueByDefault: self == .queue
        )
        return (
            CodexPromptDelivery(action: plan.primary, activeTurnID: activeTurnID),
            plan.alternate.map { CodexPromptDelivery(action: $0, activeTurnID: activeTurnID) }
        )
    }
}

enum CodexPromptDelivery: Equatable {
    case send
    case queue
    case steer(String)
    case steerUnavailable

    init(action: FollowUpAction, activeTurnID: String?) {
        switch action {
        case .send:
            self = .send
        case .queue:
            self = .queue
        case .steer:
            if let activeTurnID {
                self = .steer(activeTurnID)
            } else {
                self = .send
            }
        case .steerUnavailable:
            self = .steerUnavailable
        }
    }

    var submission: ChatComposer.Submission {
        switch self {
        case .send: .send
        case .queue: .queue
        case .steer, .steerUnavailable: .steer
        }
    }

    var steeringTurnID: String? {
        if case .steer(let turnID) = self { return turnID }
        return nil
    }
}

struct CodexFollowUpSettings: View {
    @Environment(WorkspaceState.self) private var workspace
    @AppStorage(CodexFollowUpPreference.key) private var preference = CodexFollowUpPreference.steer
    @AppStorage(CodexApprovalAuthentication.preferenceKey) private var requireDeviceAuthentication = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle(
                        "Always steer",
                        isOn: Binding(
                            get: { workspace.alwaysSteer },
                            set: { workspace.setAlwaysSteer($0) }
                        )
                    )
                    .accessibilityIdentifier("codex-always-steer-setting")
                    if !workspace.alwaysSteer {
                        Picker("Default follow-up", selection: $preference) {
                            Text("Steer").tag(CodexFollowUpPreference.steer)
                            Text("Queue").tag(CodexFollowUpPreference.queue)
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                        .accessibilityIdentifier("codex-follow-up-preference")
                    }
                } header: {
                    Text("Follow-ups")
                } footer: {
                    if workspace.alwaysSteer {
                        Text("Message queuing is turned off. Follow-ups always steer the active turn across all chats on this device.")
                    } else {
                        Text("Steer sends guidance to the current turn. Queue waits for it to finish. This setting applies to all Codex chats on this device.")
                    }
                }
                Section {
                    Toggle("Require device authentication", isOn: $requireDeviceAuthentication)
                        .accessibilityIdentifier("codex-approval-authentication-setting")
                } header: {
                    Text("Approvals")
                } footer: {
                    Text("Use Face ID, Touch ID, or your device passcode when granting Codex access from this device.")
                }
            }
            .moonpoolList()
            .navigationTitle("Codex settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
