import AuthenticationServices
import CryptoKit
import Foundation
import LocalAuthentication
import RiptideCore
import Security
import UIKit

/// Hardware-backed iOS Secure Enclave P-256 Owner Key for signing Agent Signet policy changes
/// and Owner-Sealed Standing Cron Mandates with native Face ID / Touch ID.
///
/// Outputs exact 65-byte uncompressed P-256 public key hex (`04 || X || Y`) and DER ECDSA-SHA256
/// signature hex matching `agent_signet.touchid.verify_p256_ecdsa_sha256`.
@MainActor
enum SignetOwnerSigning {
    private nonisolated static let keyTag = "app.riptide.client.signet-owner.p256.v2"
    private static var activeEnrollSession: ASWebAuthenticationSession?
    private static var cachedAuthSymbol: String?

    enum SigningError: LocalizedError {
        case cancelled
        case authenticationUnavailable
        case authenticationFailed
        case keyGenerationFailed
        case signatureFailed
        case enrollmentIncomplete(String)

        var errorDescription: String? {
            switch self {
            case .cancelled:
                "Face ID confirmation was cancelled."
            case .authenticationUnavailable:
                "Face ID or device passcode is required to seal Agent Signet policies."
            case .authenticationFailed:
                "Device authentication failed. Try again."
            case .keyGenerationFailed:
                "Could not access this device’s Secure Enclave signing key."
            case .signatureFailed:
                "Could not sign the Agent Signet policy challenge."
            case .enrollmentIncomplete(let msg):
                msg
            }
        }
    }

    static var authSymbol: String {
        if let cached = cachedAuthSymbol { return cached }
        let resolved = computeAuthSymbol()
        cachedAuthSymbol = resolved
        return resolved
    }

    nonisolated static func computeAuthSymbol() -> String {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch context.biometryType {
        case .faceID:
            return "faceid"
        case .touchID:
            return "touchid"
        case .opticID:
            return "opticid"
        default:
            return "lock.shield"
        }
    }

    static var deviceLabel: String {
        let name = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Riptide iPhone Face ID" : "Riptide · \(name)"
    }

    private static var isFixtureDemo: Bool {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.environment["RIPTIDE_DEMO"] == "1"
        #else
        false
        #endif
    }

    /// Read-only inspection of an already-provisioned device public key hex.
    /// NEVER generates a new Secure Enclave or Keychain key as a side effect and is safe to call off-main-thread.
    nonisolated static func existingPublicKeyHex() -> String? {
        #if targetEnvironment(simulator)
        return loadExistingSoftwarePublicKeyHex()
        #else
        return loadExistingSecureEnclavePublicKeyHex()
        #endif
    }

    /// Loads device signing status (existing public key hex + biometry icon) off `@MainActor`
    /// without creating any key or performing synchronous IPC inside SwiftUI `View.body`.
    static func loadDeviceSigningStatus() async -> (publicKeyHex: String, authSymbol: String) {
        let status = await Task.detached(priority: .userInitiated) {
            (
                publicKeyHex: existingPublicKeyHex() ?? "",
                authSymbol: computeAuthSymbol()
            )
        }.value
        cachedAuthSymbol = status.authSymbol
        return status
    }

    /// Returns (creating on demand) this device's permanent 65-byte uncompressed P-256 public key hex
    /// without prompting Face ID. Should only be called during explicit enrollment/signing flows.
    static func publicKeyHex() throws -> String {
        #if targetEnvironment(simulator)
        return try softwarePublicKeyHex()
        #else
        return try secureEnclavePublicKeyHex()
        #endif
    }

    /// Prompts Face ID / device passcode and signs the Hub's exact `payloadToSign` bytes.
    static func signChallenge(_ challenge: SignetOwnerChallenge, reason: String) async throws -> String {
        let authContext = LAContext()
        let biometryAvailable = authContext.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)

        if !isFixtureDemo {
            let policy = LAPolicy.deviceOwnerAuthentication
            guard authContext.canEvaluatePolicy(policy, error: nil) else {
                throw SigningError.authenticationUnavailable
            }
            let promptReason = reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (challenge.reason.isEmpty ? "Authorize Agent Signet policy change" : challenge.reason)
                : reason
            do {
                let ok = try await authContext.evaluatePolicy(policy, localizedReason: promptReason)
                guard ok else { throw SigningError.authenticationFailed }
            } catch let error as LAError {
                switch error.code {
                case .userCancel, .appCancel, .systemCancel:
                    throw SigningError.cancelled
                case .passcodeNotSet, .biometryNotAvailable, .biometryNotEnrolled:
                    throw SigningError.authenticationUnavailable
                default:
                    throw SigningError.authenticationFailed
                }
            } catch {
                throw SigningError.authenticationFailed
            }
        }

        let payload = Data(challenge.payloadToSign.utf8)
        #if targetEnvironment(simulator)
        return try signWithSoftwareKey(message: payload)
        #else
        return try signWithSecureEnclave(
            message: payload,
            authContext: authContext,
            biometryAvailable: biometryAvailable
        )
        #endif
    }

    /// Enrolls this device's Secure Enclave P-256 Owner Key with Agent Signet (1-time Passkey confirmation
    /// if another Owner Key is already enrolled on the Hub).
    static func enrollDeviceIfNeeded(
        model: AgentChatModel,
        overview: SignetOverview? = nil
    ) async throws -> Bool {
        let pubkeyHex = try publicKeyHex()
        let currentOverview: SignetOverview?
        if let overview {
            currentOverview = overview
        } else {
            currentOverview = try? await model.readSignetOverview()
        }
        if let currentOverview, currentOverview.ownerKeys.isDevicePubkeyEnrolled(pubkeyHex) {
            return true
        }

        #if targetEnvironment(simulator)
        let keyType = "ios_keychain_p256"
        #else
        let keyType = "ios_secure_enclave"
        #endif

        let started = try await model.enrollSignetOwnerKey(
            pubkeyHex: pubkeyHex,
            label: deviceLabel,
            keyType: keyType
        )
        if started.enrolled {
            return true
        }
        guard let approveURL = started.approveURL else {
            throw SigningError.enrollmentIncomplete("Agent Signet did not return an authorization URL for this device.")
        }
        guard SignetAuthURLValidator.isValidHTTPS(approveURL) else {
            throw SigningError.enrollmentIncomplete("Agent Signet returned an invalid authorization URL (HTTPS with a host is required).")
        }

        let callbackURL: URL = try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(
                url: approveURL,
                callbackURLScheme: "riptide"
            ) { url, error in
                activeEnrollSession = nil
                if let url {
                    continuation.resume(returning: url)
                } else if let authError = error as? ASWebAuthenticationSessionError,
                          authError.code == .canceledLogin {
                    continuation.resume(throwing: SigningError.cancelled)
                } else {
                    let message = error?.localizedDescription ?? "Device authorization did not complete."
                    continuation.resume(throwing: SigningError.enrollmentIncomplete(message))
                }
            }
            session.presentationContextProvider = SignetOAuthPresenter.shared
            session.prefersEphemeralWebBrowserSession = false
            activeEnrollSession = session
            if !session.start() {
                activeEnrollSession = nil
                continuation.resume(throwing: SigningError.enrollmentIncomplete("Could not open the Passkey authorization sheet."))
            }
        }

        if let comps = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false),
           let err = comps.queryItems?.first(where: { $0.name == "error" })?.value,
           !err.isEmpty {
            if err == "cancelled" { throw SigningError.cancelled }
            throw SigningError.enrollmentIncomplete("Device authorization failed: \(err)")
        }

        if !started.requestID.isEmpty {
            let status = try await model.readSignetOwnerKeyStatus(requestID: started.requestID)
            if !status.enrolled {
                throw SigningError.enrollmentIncomplete("Device authorization was not completed (\(status.status)).")
            }
        }
        return true
    }

    /// Executes an Owner-protected Agent Signet mutation:
    /// 1. Tries directly (succeeds immediately when no Owner Lock is active).
    /// 2. On HTTP 428 `SignetOwnerAuthRequiredError`, ensures this device's Secure Enclave key is enrolled,
    ///    prompts native Face ID, signs the exact challenge payload, and retries atomically.
    static func executeWithOwnerAuth<T>(
        model: AgentChatModel,
        overview: SignetOverview? = nil,
        reason: String,
        operation: (_ challengeID: String?, _ signatureHex: String?) async throws -> T
    ) async throws -> T {
        do {
            return try await operation(nil, nil)
        } catch let authRequired as SignetOwnerAuthRequiredError {
            _ = try await enrollDeviceIfNeeded(model: model, overview: overview)
            let sigHex = try await signChallenge(authRequired.challenge, reason: reason)
            return try await operation(authRequired.challenge.challengeID, sigHex)
        }
    }

    // MARK: - Secure Enclave & Keychain P-256 Storage

    #if !targetEnvironment(simulator)
    private nonisolated static func loadExistingSecureEnclavePublicKeyHex() -> String? {
        guard SecureEnclave.isAvailable else { return nil }
        let tagData = Data(keyTag.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tagData,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip,
            kSecReturnRef as String: true,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let item, CFGetTypeID(item) == SecKeyGetTypeID() else { return nil }
        let key = (item as! SecKey)
        guard let publicKey = SecKeyCopyPublicKey(key) else { return nil }
        var pubError: Unmanaged<CFError>?
        guard let pubData = SecKeyCopyExternalRepresentation(publicKey, &pubError) as Data?,
              pubData.count == 65, pubData.first == 0x04 else {
            return nil
        }
        return pubData.map { String(format: "%02x", $0) }.joined()
    }

    private static func secureEnclavePublicKeyHex() throws -> String {
        guard SecureEnclave.isAvailable else { throw SigningError.keyGenerationFailed }
        let context = LAContext()
        let biometryAvailable = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        let key = try loadOrCreateSecureEnclaveKey(authContext: nil, preferBiometryCurrentSet: biometryAvailable)
        guard let publicKey = SecKeyCopyPublicKey(key) else { throw SigningError.keyGenerationFailed }
        var pubError: Unmanaged<CFError>?
        guard let pubData = SecKeyCopyExternalRepresentation(publicKey, &pubError) as Data?,
              pubData.count == 65, pubData.first == 0x04 else {
            throw SigningError.keyGenerationFailed
        }
        return pubData.map { String(format: "%02x", $0) }.joined()
    }

    private static func signWithSecureEnclave(
        message: Data,
        authContext: LAContext,
        biometryAvailable: Bool
    ) throws -> String {
        guard SecureEnclave.isAvailable else { throw SigningError.keyGenerationFailed }
        let key = try loadOrCreateSecureEnclaveKey(
            authContext: authContext,
            preferBiometryCurrentSet: biometryAvailable
        )
        var sigError: Unmanaged<CFError>?
        guard let sigData = SecKeyCreateSignature(
            key,
            .ecdsaSignatureMessageX962SHA256,
            message as CFData,
            &sigError
        ) as Data? else {
            throw SigningError.signatureFailed
        }
        return sigData.map { String(format: "%02x", $0) }.joined()
    }

    private static func loadOrCreateSecureEnclaveKey(
        authContext: LAContext?,
        preferBiometryCurrentSet: Bool
    ) throws -> SecKey {
        let tagData = Data(keyTag.utf8)
        var query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tagData,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecReturnRef as String: true,
        ]
        if let authContext {
            query[kSecUseAuthenticationContext as String] = authContext
        } else {
            query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUISkip
        }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let item, CFGetTypeID(item) == SecKeyGetTypeID() {
            return (item as! SecKey)
        }

        let aclFlags: SecAccessControlCreateFlags = preferBiometryCurrentSet
            ? [.privateKeyUsage, .biometryCurrentSet]
            : [.privateKeyUsage, .userPresence]
        var accessError: Unmanaged<CFError>?
        let access = SecAccessControlCreateWithFlags(
            kCFAllocatorDefault,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            aclFlags,
            &accessError
        ) ?? SecAccessControlCreateWithFlags(
            kCFAllocatorDefault,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            [.privateKeyUsage, .userPresence],
            &accessError
        )
        guard let access else {
            throw SigningError.keyGenerationFailed
        }
        var attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: tagData,
                kSecAttrAccessControl as String: access,
            ],
        ]
        if let authContext {
            attributes[kSecUseAuthenticationContext as String] = authContext
        }
        var createError: Unmanaged<CFError>?
        guard let created = SecKeyCreateRandomKey(attributes as CFDictionary, &createError) else {
            throw SigningError.keyGenerationFailed
        }
        return created
    }
    #endif

    #if targetEnvironment(simulator)
    private nonisolated static func loadExistingSoftwarePublicKeyHex() -> String? {
        let account = "\(keyTag).software"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keyTag,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let raw = item as? Data,
              let restored = try? P256.Signing.PrivateKey(rawRepresentation: raw) else {
            return nil
        }
        let x963 = restored.publicKey.x963Representation
        guard x963.count == 65, x963.first == 0x04 else { return nil }
        return x963.map { String(format: "%02x", $0) }.joined()
    }

    private static func loadOrCreateSoftwareKey() throws -> P256.Signing.PrivateKey {
        let account = "\(keyTag).software"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keyTag,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
           let raw = item as? Data,
           let restored = try? P256.Signing.PrivateKey(rawRepresentation: raw) {
            return restored
        }
        let fresh = P256.Signing.PrivateKey()
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keyTag,
            kSecAttrAccount as String: account,
        ]
        _ = SecItemDelete(deleteQuery as CFDictionary)
        var addQuery = deleteQuery
        addQuery[kSecValueData as String] = fresh.rawRepresentation
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw SigningError.keyGenerationFailed
        }
        return fresh
    }

    private static func softwarePublicKeyHex() throws -> String {
        let key = try loadOrCreateSoftwareKey()
        let x963 = key.publicKey.x963Representation
        guard x963.count == 65, x963.first == 0x04 else {
            throw SigningError.keyGenerationFailed
        }
        return x963.map { String(format: "%02x", $0) }.joined()
    }

    private static func signWithSoftwareKey(message: Data) throws -> String {
        let key = try loadOrCreateSoftwareKey()
        let sig = try key.signature(for: message)
        return sig.derRepresentation.map { String(format: "%02x", $0) }.joined()
    }
    #endif
}
