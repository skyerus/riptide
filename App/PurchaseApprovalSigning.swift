import CryptoKit
import Foundation
import LocalAuthentication
import RiptideCore
import Security

struct PurchaseSignatureProof: Sendable {
    let signatureBase64: String
    let publicKeyBase64: String
    let deviceID: String
    let authMethod: String
}

/// Prompts Face ID / device passcode and signs an exact Cart Mandate digest using a hardware-backed
/// iOS Secure Enclave P-256 key protected with biometric/userPresence ACLs (software Keychain P-256
/// fallback is strictly restricted to Simulator builds).
@MainActor
enum PurchaseApprovalSigning {
    private static let keyTag = "app.riptide.client.purchase-approval.p256.v2"
    private static let deviceIDKey = "riptidePurchaseApproverDeviceID"
    private static var cachedAuthSymbol: String?

    enum SigningError: LocalizedError {
        case cancelled
        case authenticationUnavailable
        case authenticationFailed
        case keyGenerationFailed
        case signatureFailed

        var errorDescription: String? {
            switch self {
            case .cancelled:
                "Device authentication was cancelled."
            case .authenticationUnavailable:
                "Face ID or device passcode is required to approve purchases."
            case .authenticationFailed:
                "Device authentication failed. Try again to approve this purchase."
            case .keyGenerationFailed:
                "Could not create a device signing key for purchase approval."
            case .signatureFailed:
                "Could not sign the purchase mandate on this device."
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

    private static var bypassAuthenticationForSimulatorFixture: Bool {
        #if DEBUG && targetEnvironment(simulator)
        let env = ProcessInfo.processInfo.environment
        return env["RIPTIDE_FIXTURE_NAMESPACE"] != nil
            && env["RIPTIDE_FIXTURE_INLINE_PURCHASE_DEMO"] == "1"
            && env["RIPTIDE_FIXTURE_AUTO_APPROVE_PURCHASE"] == "1"
        #else
        return false
        #endif
    }

    static func sign(_ mandate: PurchaseMandate) async throws -> PurchaseSignatureProof {
        let authContext = LAContext()
        let biometryAvailable = authContext.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        let biometryType = authContext.biometryType

        if !bypassAuthenticationForSimulatorFixture {
            let policy = LAPolicy.deviceOwnerAuthentication
            guard authContext.canEvaluatePolicy(policy, error: nil) else {
                throw SigningError.authenticationUnavailable
            }

            let reason = "Approve \(mandate.totalDisplay) purchase at \(mandate.merchant) (#\(mandate.verificationCode))."
            do {
                let verified = try await authContext.evaluatePolicy(policy, localizedReason: reason)
                guard verified else { throw SigningError.authenticationFailed }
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

        let deviceID = stableDeviceID()
        let message = mandate.signingMessage

        #if targetEnvironment(simulator)
        return try signWithSoftwareKey(message: message, deviceID: deviceID)
        #else
        return try signWithSecureEnclave(
            message: message,
            deviceID: deviceID,
            authContext: authContext,
            biometryAvailable: biometryAvailable,
            biometryType: biometryType
        )
        #endif
    }

    private static func stableDeviceID() -> String {
        if let existing = UserDefaults.standard.string(forKey: deviceIDKey), !existing.isEmpty {
            return existing
        }
        let created = "ios-\(UUID().uuidString.lowercased())"
        UserDefaults.standard.set(created, forKey: deviceIDKey)
        return created
    }

    #if !targetEnvironment(simulator)
    private static func secureEnclaveAuthMethod(biometryAvailable: Bool, biometryType: LABiometryType) -> String {
        guard biometryAvailable else { return "device_passcode_secure_enclave" }
        switch biometryType {
        case .faceID:
            return "face_id_secure_enclave"
        case .touchID:
            return "touch_id_secure_enclave"
        case .opticID:
            return "optic_id_secure_enclave"
        default:
            return "device_passcode_secure_enclave"
        }
    }

    private static func signWithSecureEnclave(
        message: Data,
        deviceID: String,
        authContext: LAContext,
        biometryAvailable: Bool,
        biometryType: LABiometryType
    ) throws -> PurchaseSignatureProof {
        guard SecureEnclave.isAvailable else {
            throw SigningError.keyGenerationFailed
        }
        let tagData = Data(keyTag.utf8)
        let privateKey: SecKey
        if let existing = loadKeychainKey(tag: tagData, authContext: authContext) {
            privateKey = existing
        } else {
            privateKey = try createSecureEnclaveKey(
                tag: tagData,
                authContext: authContext,
                preferBiometryCurrentSet: biometryAvailable
            )
        }

        guard let publicKey = SecKeyCopyPublicKey(privateKey) else {
            throw SigningError.keyGenerationFailed
        }
        var pubError: Unmanaged<CFError>?
        guard let pubData = SecKeyCopyExternalRepresentation(publicKey, &pubError) as Data? else {
            throw SigningError.keyGenerationFailed
        }
        var sigError: Unmanaged<CFError>?
        guard let sigData = SecKeyCreateSignature(
            privateKey,
            .ecdsaSignatureMessageX962SHA256,
            message as CFData,
            &sigError
        ) as Data? else {
            throw SigningError.signatureFailed
        }
        return PurchaseSignatureProof(
            signatureBase64: sigData.base64EncodedString(),
            publicKeyBase64: pubData.base64EncodedString(),
            deviceID: deviceID,
            authMethod: secureEnclaveAuthMethod(biometryAvailable: biometryAvailable, biometryType: biometryType)
        )
    }

    private static func loadKeychainKey(tag: Data, authContext: LAContext) -> SecKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecUseAuthenticationContext as String: authContext,
            kSecReturnRef as String: true,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let item, CFGetTypeID(item) == SecKeyGetTypeID() else { return nil }
        return (item as! SecKey)
    }

    private static func createSecureEnclaveKey(
        tag: Data,
        authContext: LAContext,
        preferBiometryCurrentSet: Bool
    ) throws -> SecKey {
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
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
            kSecUseAuthenticationContext as String: authContext,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: tag,
                kSecAttrAccessControl as String: access,
            ],
        ]
        var createError: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &createError) else {
            throw SigningError.keyGenerationFailed
        }
        return key
    }
    #endif

    #if targetEnvironment(simulator)
    private static func signWithSoftwareKey(message: Data, deviceID: String) throws -> PurchaseSignatureProof {
        let account = "\(keyTag).software"
        let key: P256.Signing.PrivateKey
        if let raw = loadGenericKeychainSecret(account: account),
           let restored = try? P256.Signing.PrivateKey(rawRepresentation: raw) {
            key = restored
        } else {
            let fresh = P256.Signing.PrivateKey()
            try saveGenericKeychainSecret(fresh.rawRepresentation, account: account)
            key = fresh
        }
        let signature = try key.signature(for: message)
        return PurchaseSignatureProof(
            signatureBase64: signature.derRepresentation.base64EncodedString(),
            publicKeyBase64: key.publicKey.x963Representation.base64EncodedString(),
            deviceID: deviceID,
            authMethod: "device_passcode_keychain"
        )
    }

    private static func loadGenericKeychainSecret(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keyTag,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return nil }
        return item as? Data
    }

    private static func saveGenericKeychainSecret(_ data: Data, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keyTag,
            kSecAttrAccount as String: account,
        ]
        _ = SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw SigningError.keyGenerationFailed
        }
    }
    #endif
}
