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
/// iOS Secure Enclave P-256 key (falling back to a Keychain P-256 key on Simulator).
@MainActor
enum PurchaseApprovalSigning {
    private static let keyTag = "app.riptide.client.purchase-approval.p256.v1"
    private static let deviceIDKey = "riptidePurchaseApproverDeviceID"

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
        if !bypassAuthenticationForSimulatorFixture {
            let context = LAContext()
            let policy = LAPolicy.deviceOwnerAuthentication
            guard context.canEvaluatePolicy(policy, error: nil) else {
                throw SigningError.authenticationUnavailable
            }

            let reason = "Approve \(mandate.totalDisplay) purchase at \(mandate.merchant) (#\(mandate.verificationCode))."
            do {
                let verified = try await context.evaluatePolicy(policy, localizedReason: reason)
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

        if let secureEnclaveProof = try? signWithSecureEnclave(message: message, deviceID: deviceID) {
            return secureEnclaveProof
        }
        return try signWithSoftwareKey(message: message, deviceID: deviceID)
    }

    private static func stableDeviceID() -> String {
        if let existing = UserDefaults.standard.string(forKey: deviceIDKey), !existing.isEmpty {
            return existing
        }
        let created = "ios-\(UUID().uuidString.lowercased())"
        UserDefaults.standard.set(created, forKey: deviceIDKey)
        return created
    }

    private static func signWithSecureEnclave(message: Data, deviceID: String) throws -> PurchaseSignatureProof {
        guard SecureEnclave.isAvailable else {
            throw SigningError.keyGenerationFailed
        }
        let tagData = Data(keyTag.utf8)
        let privateKey: SecKey
        if let existing = loadKeychainKey(tag: tagData) {
            privateKey = existing
        } else {
            privateKey = try createSecureEnclaveKey(tag: tagData)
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
            authMethod: "face_id_secure_enclave"
        )
    }

    private static func loadKeychainKey(tag: Data) -> SecKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecReturnRef as String: true,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let item, CFGetTypeID(item) == SecKeyGetTypeID() else { return nil }
        return (item as! SecKey)
    }

    private static func createSecureEnclaveKey(tag: Data) throws -> SecKey {
        var accessError: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            kCFAllocatorDefault,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            [.privateKeyUsage],
            &accessError
        ) else {
            throw SigningError.keyGenerationFailed
        }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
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

    private static func signWithSoftwareKey(message: Data, deviceID: String) throws -> PurchaseSignatureProof {
        let account = "\(keyTag).software"
        let key: P256.Signing.PrivateKey
        if let raw = loadGenericKeychainSecret(account: account),
           let restored = try? P256.Signing.PrivateKey(rawRepresentation: raw) {
            key = restored
        } else {
            let fresh = P256.Signing.PrivateKey()
            saveGenericKeychainSecret(fresh.rawRepresentation, account: account)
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

    private static func saveGenericKeychainSecret(_ data: Data, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keyTag,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        SecItemAdd(attributes as CFDictionary, nil)
    }
}
