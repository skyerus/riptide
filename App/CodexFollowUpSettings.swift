import SwiftUI

enum CodexFollowUpPreference: String {
    case steer = "Steer"
    case queue = "Queue"

    static let key = "codexFollowUpPreference"

    func delivery(activeTurnID: String?, queueOnly: Bool) -> (primary: CodexPromptDelivery, alternate: CodexPromptDelivery?) {
        guard let activeTurnID else { return (.send, nil) }
        if queueOnly { return (.queue, nil) }
        let steer = CodexPromptDelivery.steer(activeTurnID)
        return self == .queue ? (.queue, steer) : (steer, .queue)
    }
}

enum CodexPromptDelivery {
    case send
    case queue
    case steer(String)

    var submission: ChatComposer.Submission {
        switch self {
        case .send: .send
        case .queue: .queue
        case .steer: .steer
        }
    }

    var steeringTurnID: String? {
        if case .steer(let turnID) = self { return turnID }
        return nil
    }
}

struct CodexFollowUpSettings: View {
    @AppStorage(CodexFollowUpPreference.key) private var preference = CodexFollowUpPreference.steer
    @AppStorage(CodexApprovalAuthentication.preferenceKey) private var requireDeviceAuthentication = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Default follow-up", selection: $preference) {
                        Text("Steer").tag(CodexFollowUpPreference.steer)
                        Text("Queue").tag(CodexFollowUpPreference.queue)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    .accessibilityIdentifier("codex-follow-up-preference")
                } header: {
                    Text("Default follow-up")
                } footer: {
                    Text("Steer sends guidance to the current turn. Queue waits for it to finish. This setting applies to all Codex chats on this device.")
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
