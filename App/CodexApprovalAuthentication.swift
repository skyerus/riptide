import Foundation
import LocalAuthentication
import Observation
import RiptideCore

@MainActor @Observable
final class CodexApprovalAuthentication {
    static let shared = CodexApprovalAuthentication()
    static let preferenceKey = "codexRequireDeviceAuthentication"

    private(set) var requestID: UUID?
    @ObservationIgnored private var context: LAContext?
    @ObservationIgnored private var invalidated = false

    enum Failure: LocalizedError {
        case cancelled, unavailable, failed

        var errorDescription: String? {
            switch self {
            case .cancelled: "Device authentication was cancelled."
            case .unavailable: "Device authentication is unavailable. Set up a device passcode to approve here."
            case .failed: "Device authentication failed. Try again to approve this request."
            }
        }
    }

    private init() {}

    func begin(_ id: UUID) -> Bool {
        guard requestID == nil else { return false }
        requestID = id
        context = LAContext()
        invalidated = false
        return true
    }

    func cancel(_ id: UUID) {
        guard requestID == id else { return }
        invalidated = true
        context?.invalidate()
    }

    func authenticate(_ id: UUID, decision: CodexApprovalDecision, endpoint: CodexLocalEndpoint) async throws {
        guard requestID == id, let context else { throw Failure.cancelled }
        defer {
            context.invalidate()
            self.context = nil
            requestID = nil
        }
        guard !invalidated else { throw Failure.cancelled }

        #if DEBUG && targetEnvironment(simulator)
        if endpoint.isApprovalAuthenticationFixture {
            switch ProcessInfo.processInfo.environment["RIPTIDE_CODEX_APPROVAL_AUTH_FIXTURE"] {
            case "success": return
            case "cancelled": throw Failure.cancelled
            case "unavailable": throw Failure.unavailable
            default: break
            }
        }
        #endif

        let policy = LAPolicy.deviceOwnerAuthentication
        guard context.canEvaluatePolicy(policy, error: nil) else { throw Failure.unavailable }
        let reason = decision == .acceptForSession
            ? "Approve this Codex request for the rest of this chat."
            : "Approve this Codex request."
        do {
            guard try await context.evaluatePolicy(policy, localizedReason: reason), !invalidated else {
                throw Failure.failed
            }
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .appCancel, .systemCancel: throw Failure.cancelled
            case .passcodeNotSet, .biometryNotAvailable, .biometryNotEnrolled: throw Failure.unavailable
            default: throw Failure.failed
            }
        } catch {
            throw Failure.failed
        }
    }
}
